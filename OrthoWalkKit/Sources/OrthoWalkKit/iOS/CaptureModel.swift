#if os(iOS)
import ARKit
import CoreLocation
import MetalKit
import SwiftUI

/// The camera and map view. One finger taps or drags pins; two pinch the map.
final class CaptureSurface: MTKView {
    var renderer: OrthoRenderer?
    var onTap: (CGPoint) -> Void = { _ in }
    var onTouch: () -> Void = {}
    private var start: CGPoint?
    private var dragging = false

    override init(frame: CGRect, device: MTLDevice?) {
        super.init(frame: frame, device: device)
        // Recognising a pinch cancels the touches below, so a second finger never moves a pin.
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched)))
        isAccessibilityElement = true
        accessibilityLabel = "Camera above, map below"
    }

    required init(coder: NSCoder) { fatalError("Not used") }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        guard let renderer else { return }
        renderer.mapHalfWidth = min(max(renderer.mapHalfWidth / Float(g.scale), 1), 60)
        g.scale = 1
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard start == nil, let touch = touches.first else { return }
        start = touch.location(in: self)
        dragging = false
        onTouch()
        renderer?.touchDown()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let start, let touch = touches.first else { return }
        let p = touch.location(in: self), d = CGVector(dx: p.x - start.x, dy: p.y - start.y)
        if hypot(d.dx, d.dy) > 10 { dragging = true }
        if dragging { renderer?.drag(from: start, by: d) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard start != nil, let touch = touches.first else { return }
        start = nil
        if dragging { renderer?.drop() } else { onTap(touch.location(in: self)) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        start = nil
        renderer?.cancelDrag()
    }
}

@MainActor @Observable
final class CaptureModel: NSObject {
    private(set) var status = Status(message: "Ready", good: true)
    /// A problem that has lasted long enough to interrupt for.
    private(set) var banner: String?
    private(set) var needsSettings = false
    private(set) var recording = false
    private(set) var started = false
    private(set) var pinType = PinType.presets[0]
    private(set) var result: ResultView.Stage?
    private(set) var toast: String?
    private(set) var lastMap: URL?
    private(set) var align: AlignModel?
    private var opening = false
    private var fix: CLLocation?
    var picking = false
    var naming = false

    @ObservationIgnored let surface = CaptureSurface(frame: .zero, device: nil)
    @ObservationIgnored private var renderer: OrthoRenderer?
    @ObservationIgnored private var store: CaptureStore?
    @ObservationIgnored private let location = CLLocationManager()
    @ObservationIgnored private var problem: String?
    @ObservationIgnored private var problemSince = 0.0
    /// Set when nothing can work until the user does something.
    @ObservationIgnored private var blocked: String?

    nonisolated private static var documents: URL { .documentsDirectory }
    nonisolated private static var captures: URL { documents.appending(path: "captures") }

    override init() {
        super.init()
        lastMap = SavedMap.latest(in: Self.captures)
        location.delegate = self
        location.desiredAccuracy = kCLLocationAccuracyBest
        location.activityType = .other // Others may pull positions onto Apple's roads, which OSM can't use.
        location.pausesLocationUpdatesAutomatically = false
        location.headingFilter = kCLHeadingFilterNone
        guard ARWorldTrackingConfiguration.isSupported else {
            blocked = "This iPhone doesn't support augmented reality"
            banner = blocked
            return
        }
        do {
            let r = try OrthoRenderer(view: surface)
            r.onStatus = { [weak self] s in self?.show(s) }
            r.onPinMoved = { [weak self] in self?.say("Pin moved. Finish uses both spots to correct drift.") }
            r.session.delegate = self
            surface.renderer = r
            surface.onTouch = { [weak self] in self?.picking = false }
            surface.onTap = { [weak self] p in
                guard let self else { return }
                if started { renderer?.tap(p) } else { say("Start capturing first, then tap to add a pin") }
            }
            renderer = r
        } catch {
            blocked = error.localizedDescription
            banner = blocked
        }
    }

    // MARK: Coming and going

    func resume() {
        guard let renderer else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        blocked = nil
        banner = nil
        needsSettings = false
        // Mid-capture, ARKit must find its place again. Otherwise there is no place to find.
        renderer.run(fresh: !started)
        if location.authorizationStatus == .notDetermined { location.requestWhenInUseAuthorization() }
        location.startUpdatingLocation()
        location.startUpdatingHeading()
    }

    func pause() {
        guard let renderer else { return }
        setRecording(false)
        location.stopUpdatingLocation()
        location.stopUpdatingHeading()
        // Save tiles in case the app doesn't survive the background.
        do { try renderer.flush() } catch { say("Couldn't save the map: \(error.localizedDescription)") }
        renderer.session.pause()
    }

    // MARK: Pins

    func pick(_ type: PinType) {
        picking = false
        // Takes effect right away, so skipping the name can't leave the previous type in place.
        apply(type)
        if type == .other { naming = true }
    }

    func name(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { apply(PinType(label: text)) }
    }

    /// Sets the type for new pins, and for the selected pin if there is one.
    private func apply(_ type: PinType) {
        pinType = type
        renderer?.pinType = type
        renderer?.editSelected { $0.type = type }
    }

    func undoPin() { renderer?.editSelected { $0.undo() } }
    func deletePin() { renderer?.deleteSelected() }
    func deselectPin() { renderer?.deselect() }

    // MARK: Capturing

    func toggleRecording() {
        guard let renderer, !opening else { return }
        if store == nil {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.dateFormat = "yyyyMMdd-HHmmss"
            do {
                let new = try CaptureStore(Self.captures.appending(path: format.string(from: Date())))
                // Captures run to gigabytes, so keep them out of iCloud backups.
                var folder = Self.captures, values = URLResourceValues()
                values.isExcludedFromBackup = true
                try folder.setResourceValues(values)
                store = new
                renderer.begin(new)
                started = true
            } catch { return say("Couldn't start: \(error.localizedDescription)") }
        }
        setRecording(!recording)
    }

    private func setRecording(_ on: Bool) {
        recording = on
        renderer?.recording = on
    }

    func finish() {
        guard let renderer, let s = store else { return }
        setRecording(false)
        picking = false
        result = .working("Lining up the photos", percent: 0)
        surface.isPaused = true // Leaves the GPU to the export.
        let pins = renderer.pins, aligner = renderer.aligner, queue = renderer.queue
        var lost: Error?
        do { try renderer.end() } catch { lost = error }
        Task.detached(priority: .userInitiated) { [lost] in
            let (done, map) = Self.export(s, pins, aligner, queue, lost) { stage, percent in self.progress(stage, percent) }
            await MainActor.run {
                self.store = nil
                self.started = false
                if let map { self.lastMap = map }
                self.finished(done)
            }
        }
    }

    nonisolated private func progress(_ stage: String, _ percent: Int) {
        Task { @MainActor in
            if case .working = self.result { self.result = .working(stage, percent: percent) }
        }
    }

    private func finished(_ f: ResultView.Finished) {
        surface.isPaused = false
        result = .finished(f)
        UINotificationFeedbackGenerator().notificationOccurred(f.files.isEmpty ? .error : .success)
    }

    func closeResult() { result = nil }

    /// Corrects tracking drift, or returns nil to keep the map as it was drawn live.
    nonisolated private static func refine(
        _ s: CaptureStore, _ pins: [Pin], _ aligner: GeoAligner, _ queue: MTLCommandQueue, _ progress: @escaping (String, Int) -> Void
    ) -> (tiles: CaptureStore, aligner: GeoAligner, pins: [Pin])? {
        struct Record: Encodable { var matches: Int, pin_ties: Int, moves: [[Double]] }
        do {
            let frames = try SavedFrame.readAll(s.dir)
            if frames.count < 2 { return nil }
            let refiner = Refiner(frames)
            try refiner.solve(pins: pins) { progress("Lining up the photos", $0) }
            let track = refiner.track
            let record = Record(matches: refiner.matches, pin_ties: refiner.ties, moves: track.moves.map { [$0.dx, $0.dz, $0.turn, $0.cx, $0.cz] })
            try JSONEncoder().encode(record).write(to: s.dir.appending(path: "refined.json"))
            let tiles = try CaptureStore(s.dir.appending(path: "refined"))
            try refiner.render(tiles, queue: queue) { progress("Redrawing the map", $0) }
            try tiles.close()
            return (tiles, aligner.corrected(track), pins.map { pin in
                pin.map { look in (look.onMap ? track.moves[refiner.photoOf(look)] : track.at(look.t)).apply(look) }
            })
        } catch {
            print("Could not line up the photos: \(error)") // The live map must still be exported.
            return nil
        }
    }

    nonisolated private static func export(
        _ s: CaptureStore, _ livePins: [Pin], _ liveAligner: GeoAligner, _ queue: MTLCommandQueue, _ lost: Error?,
        _ progress: @escaping (String, Int) -> Void
    ) -> (ResultView.Finished, URL?) {
        let name = s.dir.lastPathComponent, kept = "The photos and pins are in captures/\(name) in the OrthoWalk folder of the Files app."
        var files: [URL] = []
        do {
            if let lost { throw lost }
            try s.close()
            let refined = refine(s, livePins, liveAligner, queue, progress)
            let tiles = refined?.tiles ?? s, pins = refined?.pins ?? livePins, aligner = refined?.aligner ?? liveAligner
            guard let alignment = aligner.solve() else {
                return (.init(heading: "Kept, but not on the map", text: "There was no usable GPS fix, so this capture has no location. \(kept)"), nil)
            }
            let map = SavedMap(dir: s.dir, alignment: alignment, tiles: tiles.dir)
            // Pins first: they are hand-made and must survive a failed mosaic export.
            if !pins.isEmpty {
                let file = PinFile(pins, alignment)
                try file.write(to: map.pinsFile)
                let copy = documents.appending(path: map.pinsFile.lastPathComponent)
                try file.write(to: copy)
                files.append(copy)
            }
            files.append(try exportTif(tiles, alignment, "orthowalk-\(name).tif", progress))
            try map.write(compass: aligner.hasCompass)
            var text = pins.isEmpty ? "" : "Includes \(count(pins.count, "pin")). "
            if refined == nil { text += "The photos could not be lined up, so this is the map as you saw it live. " }
            text += alignment.fixes < 10
                ? "Only \(count(alignment.fixes, "GPS fix", "GPS fixes")), so the position could be well off. "
                : String(format: "GPS fixes were typically %.1f\u{A0}m from the fitted track. ", alignment.rmsMeters)
            text += "Line it up with imagery before tracing."
            return (.init(heading: "Saved to Files", text: text, preview: Preview(tiles, alignment)?.image, files: files, canLineUp: true), s.dir)
        } catch {
            return (.init(heading: "Export failed", text: "\(error.localizedDescription)\n\n\(kept)", files: files), nil)
        }
    }

    /// Written under a temporary name first, so a failure never leaves half a file behind.
    nonisolated private static func exportTif(
        _ tiles: CaptureStore, _ alignment: Alignment, _ name: String, _ progress: @escaping (String, Int) -> Void
    ) throws -> URL {
        let partial = FileManager.default.temporaryDirectory.appending(path: name), file = documents.appending(path: name)
        defer { try? FileManager.default.removeItem(at: partial) }
        try GeoTiffExporter.export(tiles.tileKeys(), load: tiles.loadTile, align: alignment, to: partial) { progress("Exporting", $0) }
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        try FileManager.default.moveItem(at: partial, to: file)
        return file
    }

    // MARK: Lining up with imagery

    func openAlign() {
        guard let dir = lastMap, !opening, !started else { return }
        opening = true // Holds off capturing while the picture loads.
        Task.detached(priority: .userInitiated) {
            let opened = Result {
                let map = try SavedMap(reading: dir)
                guard let preview = Preview(try CaptureStore(map.tiles), map.alignment, pixels: 2048) else { throw Failure("The map is empty") }
                return (map, preview, try map.pins())
            }
            await MainActor.run {
                self.opening = false
                switch opened {
                case .success(let (map, preview, pins)):
                    self.surface.isPaused = true
                    self.align = AlignModel(map, preview, pins)
                case .failure(let error): self.say("Couldn't open the map: \(error.localizedDescription)")
                }
            }
        }
    }

    func closeAlign() {
        align = nil
        surface.isPaused = false
    }

    func saveAligned() {
        guard let align else { return }
        let map = align.map, adjustment = align.adjustment, center = align.center
        self.align = nil
        result = .working("Exporting", percent: 0)
        Task.detached(priority: .userInitiated) {
            var done = ResultView.Finished(
                heading: "Saved to Files", text: "The lined-up files end in \"-aligned\". The originals are still there.", canLineUp: true
            )
            do {
                try map.save(adjustment)
                let alignment = adjustment.apply(map.alignment, center.x, center.y)
                if let pins = try map.pins() {
                    let file = Self.documents.appending(path: "orthowalk-\(map.name)-pins-aligned.geojson")
                    try adjustment.apply(pins, center.x, center.y).write(to: file)
                    done.files.append(file)
                }
                let tiles = try CaptureStore(map.tiles)
                done.files.append(try Self.exportTif(tiles, alignment, "orthowalk-\(map.name)-aligned.tif") { self.progress($0, $1) })
                done.preview = Preview(tiles, alignment)?.image
            } catch {
                done.heading = "Export failed"
                done.text = error.localizedDescription
            }
            await MainActor.run { [done] in self.finished(done) }
        }
    }

    // MARK: Status

    private func say(_ text: String) {
        toast = text
        UIAccessibility.post(notification: .announcement, argument: text)
        Task {
            try? await Task.sleep(for: .seconds(4))
            if toast == text { toast = nil }
        }
    }

    private func show(_ s: Status) {
        if s.pins > status.pins { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
        status = s
        if blocked != nil { return }
        // Only interrupt for problems that last; tracking and blur warnings can flicker.
        let now = ProcessInfo.processInfo.systemUptime, current = s.good ? nil : s.message
        if current != problem {
            problem = current
            problemSince = now
        }
        if now - problemSince < 0.5 || banner == current { return }
        // You're watching the ground, not the screen.
        if banner == nil && recording { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
        banner = current
    }

    var progress: Readout {
        if started {
            let pins = status.pins == 0 ? "" : ", \(count(status.pins, "pin"))"
            return Readout(
                headline: String(format: "%.0f m²", status.squareMeters), detail: (recording ? "" : "Paused, ") + count(status.frames, "photo") + pins
            )
        }
        if banner != nil { return Readout(headline: "Not ready yet", detail: "See the message above") }
        return Readout(headline: "Ready", detail: OrthoRenderer.hasLidar ? "Tap the pink button to start" : "No LiDAR: flat ground only")
    }

    var gps: Readout {
        _ = status // Re-evaluated with every status, so an old fix goes stale.
        if [.denied, .restricted].contains(location.authorizationStatus) { return Readout(headline: "No location", detail: "Allow it in Settings") }
        if location.accuracyAuthorization == .reducedAccuracy { return Readout(headline: "Rough GPS", detail: "Allow Precise Location") }
        guard let fix, fix.horizontalAccuracy > 0, fix.timestamp.timeIntervalSinceNow > -10 else {
            return Readout(headline: "No GPS yet", detail: "Best outdoors")
        }
        let a = fix.horizontalAccuracy
        return Readout(headline: String(format: "GPS ±%.0f m", a), detail: a > 15 ? "Too rough to use" : a > 6 ? "Still settling" : "Good")
    }
}

private func count(_ n: Int, _ one: String, _ many: String? = nil) -> String { "\(n) \(n == 1 ? one : many ?? one + "s")" }

extension CaptureModel: CLLocationManagerDelegate {
    // Delivered on the main thread, where the manager was made.
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            fix = locations.last
            for l in locations { renderer?.onLocation(l) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading heading: CLHeading) {
        MainActor.assumeIsolated { renderer?.onHeading(heading) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}

extension CaptureModel: ARSessionDelegate {
    // Delivered on the main thread, as no other queue is set.
    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            setRecording(false)
            needsSettings = (error as? ARError)?.code == .cameraUnauthorized
            blocked = needsSettings ? "Tap to allow the camera in Settings" : "The camera stopped: \(error.localizedDescription)"
            banner = blocked
        }
    }

    /// After an interruption, find the same place again so the map carries on where it was.
    nonisolated func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { true }
}
#endif
