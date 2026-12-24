#if os(iOS)
import ARKit
import MetalKit
import simd

struct Status {
    var message: String
    var good: Bool
    var squareMeters: Float = 0
    var frames = 0
    var pins = 0
    var selected: SelectedPin?
}

/// Reads ARKit, feeds the mosaic, and draws the camera view (top) and the live map (bottom).
/// Everything here runs on the main thread, once per screen refresh.
final class OrthoRenderer: NSObject, MTKViewDelegate {
    let session = ARSession()
    let queue: MTLCommandQueue
    var recording = false
    /// Metres from the middle of the map to its edge.
    var mapHalfWidth: Float = 3
    var pinType = PinType.presets[0]
    var onStatus: (Status) -> Void = { _ in }
    /// Called when a drag was too far off to be a refinement.
    var onPinMoved: () -> Void = {}
    private(set) var aligner = GeoAligner()

    /// Share of the view's height given to the map.
    static let mapShare: CGFloat = 0.45
    static let hasLidar = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)

    /// Camera pixels are ~1 mm on the ground, so this stays under one mosaic pixel.
    private static let maxBlur: Float = 8
    private static let minBrightness = 20
    private static let depthTimeout = 3.0

    private let mosaic: Mosaic
    private let background: MTLRenderPipelineState, lines: MTLRenderPipelineState, markers: MTLRenderPipelineState
    private let textures: CVMetalTextureCache
    private var store: CaptureStore?
    private var ground = GroundEstimator()

    /// View size in points; touches use the same units.
    private var size = CGSize(width: 1, height: 1)
    private var cameraHeight: CGFloat { size.height - mapHeight }
    private var mapHeight: CGFloat { size.height * Self.mapShare }

    private var trail: [SIMD2<Float>] = []
    private var frameCount = 0
    private var lastFrameTime = 0.0, lastDepth = 0.0, lastStatus = 0.0
    private var previous: (pose: simd_float4x4, time: Double)?
    private var lastMosaic: simd_float4x4?, lastSaved: simd_float4x4?
    private var mapMatrix: simd_float4x4?
    private var problem: String?

    private struct Place { var time: Double, x: Float, z: Float, top: SIMD3<Float> }
    /// Where the phone has been over the last few seconds, for pairing with GPS fixes and headings.
    private var places: [Place] = []
    private var lastYaw: Double?, lastCompassUse = 0.0

    /// What was on screen for one frame, so touches can be interpreted against it.
    private struct Seen {
        var shot: Shot
        var hasGround: Bool
        var depth: DepthMap?
        var matrix: simd_float4x4
        /// Points in the camera panel to image pixels.
        var toImage: CGAffineTransform
        var t: Int64
    }

    private var seen: Seen?, touched: Seen?
    private var recentDepth: (map: DepthMap, time: Double)?
    private(set) var pins: [Pin] = []
    private var nextPin = 1
    private var selected: Int?
    private var dragInMap = false
    private var dragStart: CGPoint?, dragAt: CGPoint?

    init(view: MTKView) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw Failure("Metal is not available") }
        self.queue = queue
        mosaic = try Mosaic(queue: queue)
        let library = try device.makeLibrary(source: ScreenShaders.source, options: nil)
        background = try device.makeRenderPipelineState(descriptor: .screen(library, "backgroundVertex", "backgroundFragment"))
        lines = try device.makeRenderPipelineState(descriptor: .screen(library, "lineVertex", "lineFragment"))
        markers = try device.makeRenderPipelineState(descriptor: .screen(library, "markerVertex", "markerFragment"))
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache else { throw Failure("Metal is not available") }
        textures = cache
        super.init()
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.835, green: 0.847, blue: 0.835, alpha: 1)
        view.preferredFramesPerSecond = 30 // The ground estimator's timings assume this, and it saves battery.
        view.delegate = self
    }

    /// `fresh` starts a new AR world instead of finding the way back into the old one.
    func run(fresh: Bool) {
        let c = ARWorldTrackingConfiguration()
        // Gravity only: ARKit's own compass alignment can turn the world part way through a walk.
        c.worldAlignment = .gravity
        if Self.hasLidar { c.frameSemantics = .sceneDepth }
        if fresh { places = [] }
        session.run(c, options: fresh ? [.resetTracking, .removeExistingAnchors] : [])
    }

    // MARK: Location

    /// Pairs a GPS fix with where the phone was at that instant. Too-vague fixes are ignored.
    func onLocation(_ l: CLLocation) {
        guard l.horizontalAccuracy > 0, l.horizontalAccuracy <= 15 else { return }
        let time = ProcessInfo.processInfo.systemUptime - Date().timeIntervalSince(l.timestamp) // the camera's clock
        guard let at = place(at: time) else { return }
        let fix = GeoAligner.Fix(
            x: Double(at.x), z: Double(at.z), lat: l.coordinate.latitude, lon: l.coordinate.longitude,
            accuracy: l.horizontalAccuracy, t: nanos(time)
        )
        aligner.addFix(fix)
        store?.log("gps.jsonl", GpsRecord(
            t_ns: fix.t, lat: fix.lat, lon: fix.lon, alt: l.altitude, accuracy: fix.accuracy, ar_x: fix.x, ar_z: fix.z, compass_yaw: lastYaw
        ))
    }

    func onHeading(_ h: CLHeading) {
        // True heading is negative until the phone knows roughly where it is.
        guard h.headingAccuracy >= 0, h.headingAccuracy <= 30, h.trueHeading >= 0 else { return }
        let time = ProcessInfo.processInfo.systemUptime - Date().timeIntervalSince(h.timestamp)
        guard time - lastCompassUse >= 0.2, let at = place(at: time), let yaw = GeoAligner.yaw(heading: h.trueHeading, top: at.top) else { return }
        aligner.addCompassYaw(yaw)
        lastYaw = yaw
        lastCompassUse = time
    }

    private func place(at time: Double) -> Place? {
        places.min { abs($0.time - time) < abs($1.time - time) }.flatMap { abs($0.time - time) <= 0.2 ? $0 : nil }
    }

    private func nanos(_ time: Double) -> Int64 { Int64(time * 1e9) }

    // MARK: Capturing

    /// Starts capturing into a fresh store.
    func begin(_ store: CaptureStore) {
        mosaic.clear()
        trail = []
        aligner = GeoAligner() // Earlier fixes may belong to another capture, or to an AR world that has since moved.
        lastYaw = nil
        frameCount = 0
        lastMosaic = nil
        lastSaved = nil
        pins = []
        nextPin = 1
        problem = nil
        deselect()
        self.store = store
    }

    /// Saves everything and detaches the store so nothing writes to it during export.
    func end() throws {
        defer {
            mosaic.clear() // Lining up the photos needs the memory.
            trail = []
            store = nil
            deselect()
        }
        try flush()
    }

    /// Writes all live tiles to the current store.
    func flush() throws { if let store { try mosaic.flush(store) } }

    // MARK: Pins. Positions are in points from the view's top left.

    private func inMap(_ p: CGPoint) -> Bool { p.y >= cameraHeight }

    private func panel(map: Bool) -> CGRect {
        map ? CGRect(x: 0, y: cameraHeight, width: size.width, height: mapHeight) : CGRect(x: 0, y: 0, width: size.width, height: cameraHeight)
    }

    /// Remembers the frame under the finger; by the time a tap ends the camera has moved on.
    func touchDown() { touched = seen }

    func tap(_ p: CGPoint) {
        guard let store else { return }
        let map = inMap(p), view = touched ?? seen
        let hit = pins.compactMap { pin in screen(pin, map, view).map { (id: pin.id, away: hypot($0.x - p.x, $0.y - p.y)) } }
            .filter { $0.away < 28 }.min { $0.away < $1.away }
        if let hit {
            selected = hit.id == selected ? nil : hit.id
        } else if let s = sighting(p, map, view) {
            pins.append(Pin(id: nextPin, type: pinType, first: s))
            selected = nextPin
            nextPin += 1
            store.savePins(pins)
        }
        lastStatus = 0
    }

    /// Moves the selected pin by the finger's travel, so the finger needn't cover the target.
    func drag(from start: CGPoint, by d: CGVector) {
        guard store != nil, let pin = pins.first(where: { $0.id == selected }) else { return }
        if dragStart == nil {
            dragInMap = inMap(start)
            let at = screen(pin, dragInMap, seen).flatMap { panel(map: dragInMap).contains($0) ? $0 : nil }
            dragStart = at ?? start
        }
        let from = dragStart!, r = panel(map: dragInMap)
        dragAt = CGPoint(x: min(max(from.x + d.dx, r.minX), r.maxX), y: min(max(from.y + d.dy, r.minY), r.maxY))
    }

    func drop() {
        if let at = dragAt, let i = pins.firstIndex(where: { $0.id == selected }), let s = sighting(at, dragInMap, seen) {
            if pins[i].add(s) { onPinMoved() }
            store?.savePins(pins)
        }
        cancelDrag()
        lastStatus = 0
    }

    func cancelDrag() { dragStart = nil; dragAt = nil }

    func deselect() { selected = nil; cancelDrag(); lastStatus = 0 }

    /// Applies `change` to the selected pin and saves.
    func editSelected(_ change: (inout Pin) -> Void) {
        guard let i = pins.firstIndex(where: { $0.id == selected }) else { return }
        change(&pins[i])
        store?.savePins(pins)
        lastStatus = 0
    }

    func deleteSelected() {
        pins.removeAll { $0.id == selected }
        store?.savePins(pins)
        deselect()
    }

    private func sighting(_ p: CGPoint, _ map: Bool, _ view: Seen?) -> Sighting? {
        if map {
            guard let m = mapMatrix else { return nil }
            let x = Float(p.x / size.width) * 2 - 1, y = 1 - Float((p.y - cameraHeight) / mapHeight) * 2
            // The map matrix ignores height, so invert the part that uses x and z.
            let flat = simd_float2x2(SIMD2(m.columns.0.x, m.columns.0.y), SIMD2(m.columns.2.x, m.columns.2.y))
            let w = flat.inverse * (SIMD2(x, y) - SIMD2(m.columns.3.x, m.columns.3.y))
            return Pin.onMap(w.x, ground.plane?.y(w.x, w.y) ?? 0, w.y)
        }
        guard let view else { return nil }
        let at = p.applying(view.toImage)
        return Pin.look(view.shot, Float(at.x), Float(at.y), depth: view.depth, hasGround: view.hasGround, t: view.t)
    }

    /// Where a pin appears in the camera or map panel, or nil if it is behind the camera.
    private func screen(_ pin: Pin, _ map: Bool, _ view: Seen?) -> CGPoint? {
        guard let m = map ? mapMatrix : view?.matrix else { return nil }
        let c = m * SIMD4(pin.fix.x, pin.y, pin.fix.z, 1)
        if c.w < 0.05 { return nil }
        let r = panel(map: map)
        return CGPoint(x: r.minX + CGFloat(c.x / c.w + 1) / 2 * r.width, y: r.minY + CGFloat(1 - c.y / c.w) / 2 * r.height)
    }

    // MARK: Each frame

    func mtkView(_ view: MTKView, drawableSizeWillChange: CGSize) {}

    func draw(in view: MTKView) {
        size = view.bounds.size
        guard size.width > 1, let frame = session.currentFrame else { return }
        let camera = frame.camera, pose = camera.transform, now = frame.timestamp
        let fresh = now != lastFrameTime
        lastFrameTime = now
        let image = cameraImage(frame.capturedImage)
        guard case .normal = camera.trackingState else {
            previous = nil
            seen = nil
            render(view, image: image, frame: frame, shot: nil, matrix: nil)
            return report(trackingMessage(camera.trackingState), false)
        }

        if fresh {
            // Held upright, the top of the phone is the camera's -X.
            places.append(Place(time: now, x: pose.columns.3.x, z: pose.columns.3.z, top: -pose.columns.0.xyz))
            if places.count > 300 { places.removeFirst(100) }
        }
        let depth = fresh ? readDepth(frame) : nil
        if depth != nil || lastDepth == 0 { lastDepth = now }
        if let depth { recentDepth = (depth, now) }
        let bare = shot(camera, Plane(a: 0, b: 0, c: 0))
        if fresh { ground.update(groundPoints(frame, depth, bare), camera: bare.position) }
        let shot = ground.plane.map { self.shot(camera, $0) }
        let blur = fresh ? blurPixels(camera, now, shot) : 0

        var message = "Ready", good = true
        if let shot {
            if (shot.groundAt(shot.cx, shot.cy).map { shot.quality($0.x, $0.y) } ?? 0) == 0 {
                message = "Tilt the phone down more"; good = false
            } else if recording, let store, let image {
                message = "Capturing"
                if blur > Self.maxBlur {
                    message = "Slow down, photos are blurring"; good = false
                } else if depth != nil || !Self.hasLidar {
                    if !capture(frame, pose, shot, depth, image, store) { message = "Too dark. Check the lens isn't covered"; good = false }
                } else if now - lastDepth > Self.depthTimeout {
                    // Better a flat projection than nothing, but objects will smear.
                    message = "No depth here, raised objects will smear"; good = false
                    if fresh { _ = capture(frame, pose, shot, nil, image, store) }
                }
            }
        } else {
            message = "Point at the ground and move slowly"; good = false
        }

        let panel = CGSize(width: size.width, height: cameraHeight)
        let matrix = camera.projectionMatrix(for: .portrait, viewportSize: panel, zNear: 0.1, zFar: 50) * camera.viewMatrix(for: .portrait)
        let pixels = camera.imageResolution
        seen = Seen(
            shot: shot ?? bare, hasGround: shot != nil, depth: recentDepth.flatMap { now - $0.time < 0.2 ? $0.map : nil }, matrix: matrix,
            toImage: CGAffineTransform(scaleX: 1 / panel.width, y: 1 / panel.height)
                .concatenating(frame.displayTransform(for: .portrait, viewportSize: panel).inverted())
                .concatenating(CGAffineTransform(scaleX: pixels.width, y: pixels.height)),
            t: nanos(now)
        )
        updateMap(pose)
        render(view, image: image, frame: frame, shot: shot, matrix: matrix)
        if let error = problem ?? store?.error { message = "Storage error: \(error)"; good = false }
        report(message, good)
    }

    /// Returns false if the image was too dark to use, for example with the lens covered.
    private func capture(
        _ frame: ARFrame, _ pose: simd_float4x4, _ shot: Shot, _ depth: DepthMap?, _ image: CameraImage, _ store: CaptureStore
    ) -> Bool {
        let draw = moved(lastMosaic, pose, 0.12, 6), save = moved(lastSaved, pose, 0.35, 15) && !store.busy
        if !draw && !save { return true }
        if brightness(frame.capturedImage) < Self.minBrightness { return false }
        if draw {
            do {
                try mosaic.add(shot, SurfaceMesh(shot: shot, depth: depth), image, store)
                lastMosaic = pose
                trail.append(SIMD2(shot.position.x, shot.position.z))
            } catch { problem = error.localizedDescription }
        }
        if save {
            store.saveFrame(frame.capturedImage, shot, t: nanos(frame.timestamp), depth: depth)
            lastSaved = pose
            frameCount += 1
        }
        return true
    }

    /// Mean brightness (0-255) over a sparse grid.
    private func brightness(_ image: CVPixelBuffer) -> Int {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        var sum = 0, n = 0
        for row in Swift.stride(from: 0, to: CVPixelBufferGetHeightOfPlane(image, 0), by: 40) {
            for col in Swift.stride(from: 0, to: CVPixelBufferGetWidthOfPlane(image, 0), by: 40) {
                sum += Int(base[row * stride + col])
                n += 1
            }
        }
        return sum / max(n, 1)
    }

    private func moved(_ from: simd_float4x4?, _ to: simd_float4x4, _ meters: Float, _ degrees: Float) -> Bool {
        guard let from else { return true }
        return distance(from, to) > meters || angle(from, to) * 180 / .pi > degrees
    }

    private func distance(_ a: simd_float4x4, _ b: simd_float4x4) -> Float { simd_distance(a.columns.3, b.columns.3) }

    private func angle(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        2 * acos(min(1, abs(simd_dot(simd_quatf(a).vector, simd_quatf(b).vector))))
    }

    /// Motion during the exposure, in camera pixels.
    private func blurPixels(_ camera: ARCamera, _ now: Double, _ shot: Shot?) -> Float {
        defer { previous = (camera.transform, now) }
        guard let previous, let shot else { return 0 }
        let dt = Float(now - previous.time)
        if dt <= 0 || dt > 0.2 { return 0 }
        let rate = angle(previous.pose, camera.transform) / dt + distance(previous.pose, camera.transform) / dt / shot.heightAboveGround
        return rate * Float(camera.exposureDuration) * shot.fx
    }

    /// Pose and intrinsics both refer to the unrotated sensor image, so how the phone is held is irrelevant.
    private func shot(_ camera: ARCamera, _ plane: Plane) -> Shot {
        let t = camera.transform, k = camera.intrinsics
        return Shot(
            rotation: simd_float3x3(rows: [t.columns.0.xyz, t.columns.1.xyz, t.columns.2.xyz]), position: t.columns.3.xyz,
            fx: k.columns.0.x, fy: k.columns.1.y, cx: k.columns.2.x, cy: k.columns.2.y,
            width: Float(camera.imageResolution.width), height: Float(camera.imageResolution.height), ground: plane
        )
    }

    /// LiDAR depth, or nil if there is none worth using, as when strong sun drowns it out.
    private func readDepth(_ frame: ARFrame) -> DepthMap? {
        guard let data = frame.sceneDepth else { return nil }
        let map = data.depthMap
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(map)
        let sure = data.confidenceMap
        if let sure { CVPixelBufferLockBaseAddress(sure, .readOnly) }
        defer { if let sure { CVPixelBufferUnlockBaseAddress(sure, .readOnly) } }
        let sureBase = sure.flatMap { CVPixelBufferGetBaseAddress($0) }
        let sureStride = sure.map { CVPixelBufferGetBytesPerRow($0) } ?? 0
        var mm = [UInt16](repeating: 0, count: w * h)
        var known = 0
        for row in 0..<h {
            let meters = (base + row * stride).assumingMemoryBound(to: Float32.self)
            let trust = sureBase.map { ($0 + row * sureStride).assumingMemoryBound(to: UInt8.self) }
            for col in 0..<w {
                let d = meters[col]
                if let trust, trust[col] < UInt8(ARConfidenceLevel.medium.rawValue) { continue }
                guard d > 0, d < 60 else { continue }
                mm[row * w + col] = UInt16(d * 1000)
                known += 1
            }
        }
        if known < w * h / 5 { return nil }
        // Both images cover the same view.
        let size = frame.camera.imageResolution
        return DepthMap(
            width: w, height: h, mm: mm, imageU: SIMD3(Float(size.width) / Float(w), 0, 0), imageV: SIMD3(0, Float(size.height) / Float(h), 0)
        )
    }

    /// A sparse sample of the depth map in the world, or without LiDAR the points ARKit is tracking.
    private func groundPoints(_ frame: ARFrame, _ depth: DepthMap?, _ shot: Shot) -> [SIMD3<Float>] {
        var out: [SIMD3<Float>] = []
        if let depth {
            let step = max(2, depth.width / 40)
            for row in stride(from: depth.height / 10, to: depth.height * 9 / 10, by: step) {
                for col in stride(from: depth.width / 10, to: depth.width * 9 / 10, by: step) {
                    let mm = depth.mm[row * depth.width + col]
                    if mm < 200 || mm > 5000 { continue }
                    let at = depth.image(Float(col) + 0.5, Float(row) + 0.5)
                    out.append(shot.position + Float(mm) / 1000 * shot.ray(at.x, at.y))
                }
            }
        }
        if out.count < 100, let cloud = frame.rawFeaturePoints { out += cloud.points }
        return out
    }

    private func report(_ message: String, _ good: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastStatus < 0.2 { return }
        lastStatus = now
        onStatus(Status(
            message: message, good: good, squareMeters: mosaic.coveredSquareMeters, frames: frameCount, pins: pins.count,
            selected: pins.first { $0.id == selected }.map(describe)
        ))
    }

    private func describe(_ pin: Pin) -> SelectedPin {
        var bearings: [Float] = []
        if let m = mapMatrix {
            // Undo the map's separate x and y scales so angles come out true.
            let right = simd_normalize(SIMD2(m.columns.0.x, m.columns.2.x)), up = simd_normalize(SIMD2(m.columns.0.y, m.columns.2.y))
            bearings = pin.viewpoints.map { atan2(simd_dot(right, $0), simd_dot(up, $0)) }
        }
        return SelectedPin(name: pin.name, icon: Icon(pin.type), sigma: pin.fix.sigma, canUndo: pin.canUndo, bearings: bearings)
    }

    private func trackingMessage(_ state: ARCamera.TrackingState) -> String {
        switch state {
        case .limited(.excessiveMotion): "Slow down to keep tracking"
        case .limited(.insufficientFeatures): "Can't track. Find more light or a surface with texture"
        case .limited(.relocalizing): "Lost your place. Point at ground you already captured"
        default: "Move the phone slowly to start tracking"
        }
    }

    // MARK: Drawing

    private func cameraImage(_ buffer: CVPixelBuffer) -> CameraImage? {
        func plane(_ i: Int, _ format: MTLPixelFormat) -> CVMetalTexture? {
            var out: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(
                nil, textures, buffer, nil, format, CVPixelBufferGetWidthOfPlane(buffer, i), CVPixelBufferGetHeightOfPlane(buffer, i), i, &out
            )
            return out
        }
        guard CVPixelBufferGetPlaneCount(buffer) == 2, let y = plane(0, .r8Unorm), let c = plane(1, .rg8Unorm),
              let luma = CVMetalTextureGetTexture(y), let chroma = CVMetalTextureGetTexture(c) else { return nil }
        return CameraImage(luma: luma, chroma: chroma, keepAlive: [y, c])
    }

    /// Heading-up map centred on the user. Keeps the last position when tracking is lost.
    private func updateMap(_ pose: simd_float4x4) {
        // "Up" on screen, flattened: works both looking straight down and looking ahead.
        let up = -pose.columns.0.xyz - pose.columns.2.xyz
        let length = hypot(up.x, up.z)
        if length < 0.05 { return }
        let dx = up.x / length, dz = up.z / length
        let hw = mapHalfWidth, hh = hw * Float(mapHeight / size.width)
        // Sit a little below centre so more of what's ahead is visible.
        let cx = pose.columns.3.x + dx * hh * 0.3, cz = pose.columns.3.z + dz * hh * 0.3
        mapMatrix = simd_float4x4(columns: (
            SIMD4(-dz / hw, dx / hh, 0, 0), SIMD4(0, 0, 0, 0), SIMD4(dx / hw, dz / hh, 0, 0),
            SIMD4((cx * dz - cz * dx) / hw, -(cx * dx + cz * dz) / hh, 0, 1)
        ))
    }

    private func render(_ view: MTKView, image: CameraImage?, frame: ARFrame, shot: Shot?, matrix: simd_float4x4?) {
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let commands = queue.makeCommandBuffer(), let e = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        let scale = view.drawableSize.width / size.width
        func use(_ r: CGRect) {
            e.setViewport(MTLViewport(
                originX: r.minX * scale, originY: r.minY * scale, width: r.width * scale, height: r.height * scale, znear: 0, zfar: 1
            ))
            let top = Int(r.minY * scale), bottom = min(Int(r.maxY * scale), Int(view.drawableSize.height))
            e.setScissorRect(MTLScissorRect(x: 0, y: top, width: Int(view.drawableSize.width), height: max(bottom - top, 1)))
        }
        use(panel(map: false))
        if let image, let chroma = image.chroma {
            let t = frame.displayTransform(for: .portrait, viewportSize: panel(map: false).size).inverted()
            // Triangle strip corners in view coordinates, whose y points down.
            var uv = [(0, 1), (1, 1), (0, 0), (1, 0)].map { (x, y) -> SIMD2<Float> in
                let p = CGPoint(x: x, y: y).applying(t)
                return SIMD2(Float(p.x), Float(p.y))
            }
            e.setRenderPipelineState(background)
            e.setVertexBytes(&uv, length: MemoryLayout<SIMD2<Float>>.stride * 4, index: 0)
            e.setFragmentTexture(image.luma, index: 0)
            e.setFragmentTexture(chroma, index: 1)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        if let matrix {
            if let shot { mosaic.draw(e, matrix, ground: shot.ground, tint: true) }
            drawPins(e, map: false, scale)
        }
        if let mapMatrix {
            use(panel(map: true))
            mosaic.draw(e, mapMatrix, ground: Plane(a: 0, b: 0, c: 0), tint: false)
            drawLine(e, trail.suffix(4096), mapMatrix)
            if let shot {
                let corners = [(0, 0), (shot.width, 0), (shot.width, shot.height), (0, shot.height), (0, 0)].compactMap { shot.groundAt($0.0, $0.1) }
                if corners.count == 5 { drawLine(e, corners[...], mapMatrix) }
            }
            drawPins(e, map: true, scale)
        }
        e.endEncoding()
        commands.addCompletedHandler { _ in withExtendedLifetime(image) {} }
        commands.present(drawable)
        commands.commit()
    }

    /// Metal's own lines are one pixel wide, so draw each stretch as a thin rectangle.
    private func drawLine(_ e: MTLRenderCommandEncoder, _ points: ArraySlice<SIMD2<Float>>, _ matrix: simd_float4x4) {
        if points.count < 2 { return }
        let half = 2 * mapHalfWidth / Float(size.width) // one point, in metres
        var corners: [SIMD2<Float>] = []
        for (a, b) in zip(points, points.dropFirst()) {
            let d = b - a, length = simd_length(d)
            if length < 1e-5 { continue }
            let side = SIMD2(-d.y, d.x) / length * half
            corners += [a - side, a + side, b - side, b - side, a + side, b + side]
        }
        guard !corners.isEmpty, let buffer = queue.device.makeBuffer(bytes: corners, length: corners.count * MemoryLayout<SIMD2<Float>>.stride) else { return }
        var matrix = matrix
        e.setRenderPipelineState(lines)
        e.setVertexBuffer(buffer, offset: 0, index: 0)
        e.setVertexBytes(&matrix, length: MemoryLayout<simd_float4x4>.stride, index: 1)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: corners.count)
    }

    private func drawPins(_ e: MTLRenderCommandEncoder, map: Bool, _ scale: CGFloat) {
        let r = panel(map: map)
        e.setRenderPipelineState(markers)
        for pin in pins {
            let active = pin.id == selected
            let dragged = active && dragInMap == map ? dragAt : nil
            guard let at = dragged ?? screen(pin, map, seen), r.insetBy(dx: -1, dy: -1).contains(at) else { continue }
            var marker = SIMD4<Float>(
                Float((at.x - r.minX) / r.width) * 2 - 1, 1 - Float((at.y - r.minY) / r.height) * 2,
                Float(size.width * scale) * (active ? 0.09 : 0.045), active ? 1 : 0
            )
            e.setVertexBytes(&marker, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            e.setFragmentBytes(&marker, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            e.drawPrimitives(type: .point, vertexStart: 0, vertexCount: 1)
        }
    }
}

private extension SIMD4<Float> { var xyz: SIMD3<Float> { SIMD3(x, y, z) } }
#endif
