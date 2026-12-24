import SwiftUI

/// Line icons on a 24-unit grid, shared with the Android app.
enum Icon: String, CaseIterable {
    case align = "M12,2v5M12,17v5M2,12h5M17,12h5M6,12a6,6 0 1,0 12,0a6,6 0 1,0 -12,0"
    case bench = "M4,6H20M4,10H20M3,14H21M6,14V19M18,14V19"
    case check = "M4,12.5L9.5,18L20,6.5"
    case corner = "M12,3V21M12,3L3,7V18L12,21M12,3L21,7V18L12,21"
    case delete = "M4,7H20M9,7V4H15V7M6.5,7L7.5,20H16.5L17.5,7M10.5,11V16M13.5,11V16"
    case hydrant = "M8,20V9A4,4 0 0 1 16,9V20M6,20H18M6.5,9H17.5M12,3V5M8,13H5V15H8M16,13H19V15H16"
    case lamp = "M8,21H14M11,21V7A4,4 0 0 1 19,7M16,8H22L20.5,11H17.5Z"
    case other = "M12,21L6,13A7,7 0 1 1 18,13ZM10,9a2,2 0 1,0 4,0a2,2 0 1,0 -4,0"
    case path = "M3,19a2,2 0 1,0 4,0a2,2 0 1,0 -4,0M17,5a2,2 0 1,0 4,0a2,2 0 1,0 -4,0M7,19H14A3.5,3.5 0 0 0 14,12H10A3.5,3.5 0 0 1 10,5H17"
    case tree = "M6,9a6,6 0 1,0 12,0a6,6 0 1,0 -12,0M12,9V21M12,14L15,11.5"
    case undo = "M9,5L4,10L9,15M4,10H14A5,5 0 0 1 14,20H10"

    init(_ type: PinType) {
        switch type.label {
        case "Tree": self = .tree
        case "Building corner": self = .corner
        case "Path point": self = .path
        case "Bench": self = .bench
        case "Street lamp": self = .lamp
        case "Fire hydrant": self = .hydrant
        default: self = .other
        }
    }

    /// Reads the parts of SVG path syntax used above: M, L, H, V, Z, and arcs that are circular.
    var path: Path {
        var path = Path()
        var at = CGPoint.zero, start = CGPoint.zero
        let scanner = Scanner(string: rawValue)
        scanner.charactersToBeSkipped = CharacterSet(charactersIn: " ,")
        while let command = scanner.scanCharacter() {
            let relative = command.isLowercase
            func number() -> CGFloat { scanner.scanDouble().map { CGFloat($0) } ?? 0 }
            func point() -> CGPoint {
                let x = number(), y = number()
                return relative ? CGPoint(x: at.x + x, y: at.y + y) : CGPoint(x: x, y: y)
            }
            switch command.uppercased() {
            case "M": at = point(); start = at; path.move(to: at)
            case "L": at = point(); path.addLine(to: at)
            case "H": at.x = (relative ? at.x : 0) + number(); path.addLine(to: at)
            case "V": at.y = (relative ? at.y : 0) + number(); path.addLine(to: at)
            case "Z": at = start; path.closeSubpath()
            case "A":
                let radius = number()
                _ = number(); _ = number() // second radius and tilt
                let large = number() == 1, clockwise = number() == 1
                let to = point()
                path.addCircular(from: at, to: to, radius: radius, large: large, clockwise: clockwise)
                at = to
            default: assertionFailure("Unknown path command \(command)")
            }
        }
        return path
    }
}

private extension Path {
    mutating func addCircular(from a: CGPoint, to b: CGPoint, radius: CGFloat, large: Bool, clockwise: Bool) {
        let dx = b.x - a.x, dy = b.y - a.y, half = hypot(dx, dy) / 2
        let r = max(radius, half)
        // The centre is off to one side of the chord's middle.
        let away = sqrt(r * r - half * half) * (large == clockwise ? -1 : 1) / (2 * half)
        let c = CGPoint(x: (a.x + b.x) / 2 - dy * away, y: (a.y + b.y) / 2 + dx * away)
        let from = atan2(a.y - c.y, a.x - c.x)
        var sweep = atan2(b.y - c.y, b.x - c.x) - from
        if clockwise && sweep < 0 { sweep += 2 * .pi }
        if !clockwise && sweep > 0 { sweep -= 2 * .pi }
        addRelativeArc(center: c, radius: r, startAngle: .radians(from), delta: .radians(sweep))
    }
}

struct IconView: View {
    var icon: Icon
    var size: CGFloat = 28

    var body: some View {
        icon.path.applying(CGAffineTransform(scaleX: size / 24, y: size / 24))
            .stroke(Paints.asphalt, style: StrokeStyle(lineWidth: size / 12, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
