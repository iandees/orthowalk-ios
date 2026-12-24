#if os(iOS)
import SwiftUI
import UIKit
import simd

@MainActor @Observable
final class AlignModel {
    let map: SavedMap
    var adjustment: Adjustment
    /// How strongly the mosaic covers the imagery, 0 to 1.
    var strength = 0.7
    /// What the map turns and resizes about, in mercator metres.
    let center: SIMD2<Double>
    fileprivate let picture: CGImage
    /// The picture's top left, top right and bottom left corners before adjusting, in mercator metres.
    fileprivate let corners: [SIMD2<Double>]
    fileprivate let pins: [SIMD2<Double>]

    init(_ map: SavedMap, _ preview: Preview, _ pins: PinFile?) {
        let a = map.alignment
        func at(_ e: Double, _ n: Double) -> SIMD2<Double> {
            SIMD2(Mercator.x(a.frame.lon(a.scale * e + a.te)), Mercator.y(a.frame.lat(a.scale * n + a.tn)))
        }
        self.map = map
        picture = preview.image
        corners = [at(preview.west, preview.north), at(preview.east, preview.north), at(preview.west, preview.south)]
        center = (corners[1] + corners[2]) / 2
        self.pins = pins?.features.map { SIMD2(Mercator.x($0.geometry.coordinates[0]), Mercator.y($0.geometry.coordinates[1])) } ?? []
        adjustment = map.adjustment()
    }

    fileprivate func moved(_ p: SIMD2<Double>) -> SIMD2<Double> {
        let q = adjustment.move(p.x, p.y, center.x, center.y)
        return SIMD2(q.x, q.y)
    }

    var summary: String {
        let ground = 1 / cosh(center.y / Mercator.r) // metres on the ground per mercator metre
        return String(
            format: "Moved %.1f m %@, %.1f m %@", abs(adjustment.dx * ground), adjustment.dx < 0 ? "west" : "east",
            abs(adjustment.dy * ground), adjustment.dy < 0 ? "south" : "north"
        )
    }
}

/// Drag the mosaic over aerial imagery until they match.
struct AlignView: View {
    @Bindable var model: AlignModel
    var cancel: () -> Void, save: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Board(model: model, adjustment: model.adjustment, strength: model.strength)
            VStack(alignment: .leading, spacing: 8) {
                Text(model.summary).font(.sign(20)).monospacedDigit()
                Text(String(format: "Turned %.1f°, size %.1f%%. ", model.adjustment.turn, model.adjustment.scale * 100)
                    + "Drag to move, twist to turn, pinch to zoom. Imagery: Esri, which learns the area you view.")
                    .font(.system(size: 14)).foregroundStyle(Paints.worn).fixedSize(horizontal: false, vertical: true)
                slider("Picture strength", $model.strength, 0...1)
                slider("Size", $model.adjustment.scale, 0.9...1.1)
                HStack(spacing: 10) {
                    ActionButton(label: "Cancel", action: cancel)
                    ActionButton(label: "Reset") { model.adjustment = Adjustment() }
                    ActionButton(label: "Save", color: Paints.surveyPink, ink: .white, action: save)
                }
            }
            .foregroundStyle(Paints.asphalt)
            .padding(EdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 20))
        }
        .background(.white)
    }

    private func slider(_ label: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(label).font(.system(size: 15)).frame(width: 116, alignment: .leading)
            Slider(value: value, in: range).tint(Paints.surveyPink).accessibilityLabel(label)
        }
    }
}

private struct Board: UIViewRepresentable {
    var model: AlignModel
    // Passed in so that SwiftUI sees them change.
    var adjustment: Adjustment
    var strength: Double

    func makeUIView(context: Context) -> BoardView { BoardView(model) }
    func updateUIView(_ view: BoardView, context: Context) { view.place() }
}

/// Imagery is this view's own drawing; the mosaic and pins are layers on top, so they move cheaply.
private final class BoardView: UIView {
    private let model: AlignModel
    private let imagery = Imagery()
    private let picture = CALayer(), pins = CAShapeLayer(), notice = UILabel()
    // The view: its centre in mercator metres, and points per metre (zero until it has a size).
    private var center2 = SIMD2<Double>.zero
    private var ppm = 0.0
    private var fingers: [UITouch] = []
    private var last: (x: CGFloat, y: CGFloat, span: CGFloat, angle: CGFloat)?
    private var twist = 0.0
    private static let maxZoom = 19 // Past this Esri often answers with a "no data" tile.
    private static let twistSlop = 6.0

    init(_ model: AlignModel) {
        self.model = model
        super.init(frame: .zero)
        backgroundColor = UIColor(Paints.concrete)
        isMultipleTouchEnabled = true
        clipsToBounds = true
        contentMode = .redraw
        picture.contents = model.picture
        picture.anchorPoint = .zero
        picture.bounds = CGRect(x: 0, y: 0, width: model.picture.width, height: model.picture.height)
        pins.fillColor = UIColor(Paints.surveyPink).cgColor
        pins.strokeColor = UIColor.white.cgColor
        pins.lineWidth = 2
        layer.addSublayer(picture)
        layer.addSublayer(pins)
        notice.text = "  Imagery didn't load. Check your connection."
        notice.font = .systemFont(ofSize: 16)
        notice.textColor = UIColor(Paints.asphalt)
        notice.backgroundColor = .white
        notice.isHidden = true
        addSubview(notice)
        imagery.arrived = { [weak self] in
            guard let self else { return }
            notice.isHidden = !imagery.failed
            setNeedsDisplay()
        }
        isAccessibilityElement = true
        accessibilityLabel = "Your map over aerial imagery"
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        notice.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 40)
        if ppm == 0 && bounds.width > 0 && bounds.height > 0 {
            // Start with room around the map to drag it into.
            let wide = simd_distance(model.corners[1], model.corners[0]), tall = simd_distance(model.corners[2], model.corners[0])
            ppm = 0.6 * min(bounds.width / max(wide, 1), bounds.height / max(tall, 1))
            center2 = model.center + SIMD2(model.adjustment.dx, model.adjustment.dy)
        }
        place()
    }

    private func screen(_ p: SIMD2<Double>) -> CGPoint {
        CGPoint(x: (p.x - center2.x) * ppm + bounds.midX, y: (center2.y - p.y) * ppm + bounds.midY)
    }

    /// Puts the mosaic and pins where the adjustment says.
    func place() {
        if ppm == 0 { return }
        let to = model.corners.map { screen(model.moved($0)) }
        let w = CGFloat(model.picture.width), h = CGFloat(model.picture.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.setAffineTransform(CGAffineTransform(
            a: (to[1].x - to[0].x) / w, b: (to[1].y - to[0].y) / w, c: (to[2].x - to[0].x) / h, d: (to[2].y - to[0].y) / h,
            tx: to[0].x, ty: to[0].y
        ))
        picture.opacity = Float(model.strength)
        let dots = CGMutablePath()
        for p in model.pins {
            let at = screen(model.moved(p))
            dots.addEllipse(in: CGRect(x: at.x - 6, y: at.y - 6, width: 12, height: 12))
        }
        pins.path = dots
        CATransaction.commit()
    }

    override func draw(_ rect: CGRect) {
        if ppm == 0 { return }
        let world = 2 * .pi * Mercator.r
        let z = min(max(Int(log2(world * ppm / 256).rounded(.up)), 0), Self.maxZoom)
        let tile = world / Double(1 << z), last = (1 << z) - 1
        let w = Double(bounds.width) / 2 / ppm, h = Double(bounds.height) / 2 / ppm
        func index(_ v: Double) -> Int { min(max(Int((v / tile).rounded(.down)), 0), last) }
        for col in index(center2.x - w + world / 2)...index(center2.x + w + world / 2) {
            for row in index(world / 2 - center2.y - h)...index(world / 2 - center2.y + h) {
                let a = screen(SIMD2(Double(col) * tile - world / 2, world / 2 - Double(row) * tile))
                let to = CGRect(x: a.x, y: a.y, width: tile * ppm, height: tile * ppm)
                if let image = imagery.get(z, col, row) {
                    image.draw(in: to)
                    continue
                }
                // Until it arrives, stretch whatever wider tile is already here.
                for up in 1...4 where up <= z {
                    guard let wider = imagery.peek(z - up, col >> up, row >> up)?.cgImage else { continue }
                    let part = wider.width >> up, mask = (1 << up) - 1
                    if let crop = wider.cropping(to: CGRect(x: (col & mask) * part, y: (row & mask) * part, width: part, height: part)) {
                        UIImage(cgImage: crop).draw(in: to)
                    }
                    break
                }
            }
        }
    }

    // One finger moves the picture. Two move and zoom the view, and twisting turns the picture.

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        fingers += touches
        restart()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        fingers.removeAll { touches.contains($0) }
        restart()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { touchesEnded(touches, with: event) }

    private func restart() {
        twist = 0
        last = hold()
    }

    private func hold() -> (x: CGFloat, y: CGFloat, span: CGFloat, angle: CGFloat)? {
        let p = fingers.prefix(2).map { $0.location(in: self) }
        guard let a = p.first else { return nil }
        guard p.count == 2 else { return (a.x, a.y, 0, 0) }
        let b = p[1]
        return ((a.x + b.x) / 2, (a.y + b.y) / 2, hypot(b.x - a.x, b.y - a.y), atan2(b.y - a.y, b.x - a.x)) // Clockwise on screen.
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard ppm > 0, let from = last, let to = hold() else { return }
        last = to
        let shift = SIMD2(Double(to.x - from.x), -Double(to.y - from.y)) / ppm
        if fingers.count == 1 {
            model.adjustment.dx += shift.x
            model.adjustment.dy += shift.y
            return place()
        }
        center2 -= shift
        if from.span > 0 && to.span > 0 { ppm = min(max(ppm * Double(to.span / from.span), 0.2), 400) }
        let by = degrees(GeoAligner.wrap(Double(to.angle - from.angle)))
        // A pinch always wobbles a little, so turning starts only after a deliberate twist.
        if abs(twist) > Self.twistSlop { model.adjustment.turn += by }
        twist += by
        place()
        setNeedsDisplay()
    }
}

/// Esri World Imagery tiles, which OpenStreetMap editors may trace from. Kept in memory only.
@MainActor
private final class Imagery {
    var arrived: () -> Void = {}
    private(set) var failed = false
    private let cache = NSCache<NSString, UIImage>()
    private var asked = Set<String>()
    private let web: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpAdditionalHeaders = ["User-Agent": "OrthoWalk"]
        c.timeoutIntervalForRequest = 10
        return URLSession(configuration: c)
    }()

    init() { cache.countLimit = 250 } // about 60 MB

    deinit { web.invalidateAndCancel() }

    func peek(_ z: Int, _ x: Int, _ y: Int) -> UIImage? { cache.object(forKey: "\(z)/\(y)/\(x)" as NSString) }

    func get(_ z: Int, _ x: Int, _ y: Int) -> UIImage? {
        if let hit = peek(z, x, y) { return hit }
        let key = "\(z)/\(y)/\(x)"
        guard asked.insert(key).inserted else { return nil }
        Task { [weak self, web] in
            let url = URL(string: "https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/\(key)")!
            let image = (try? await web.data(from: url)).flatMap { UIImage(data: $0.0) }
            guard let self else { return }
            failed = image == nil
            if let image { cache.setObject(image, forKey: key as NSString) }
            arrived()
            // After a failure ask again later, but not on the very next redraw.
            if image == nil { try? await Task.sleep(for: .seconds(3)) }
            asked.remove(key)
            if image == nil { arrived() }
        }
        return nil
    }
}
#endif
