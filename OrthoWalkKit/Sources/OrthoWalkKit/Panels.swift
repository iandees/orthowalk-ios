import SwiftUI

/// Colours borrowed from the street: fresh paint, concrete, asphalt, and survey-marking pink.
enum Paints {
    static let concrete = Color(red: 0.835, green: 0.847, blue: 0.835)
    static let asphalt = Color(red: 0.169, green: 0.188, blue: 0.2)
    static let worn = Color(red: 0.353, green: 0.38, blue: 0.396) // secondary text, 6:1 on white
    static let surveyPink = Color(red: 0.788, green: 0.063, blue: 0.373)
    static let safetyYellow = Color(red: 1, green: 0.796, blue: 0.02)
    static let waterBlue = Color(red: 0.039, green: 0.384, blue: 0.722)
}

extension Font {
    /// Condensed and bold, like street signs.
    static func sign(_ size: CGFloat) -> Font { .system(size: size, weight: .bold).width(.condensed) }
}

struct SelectedPin: Equatable {
    var name: String
    var icon: Icon
    var sigma: Float
    var canUndo: Bool
    /// Clockwise from the top of the map, from the pin towards each viewpoint.
    var bearings: [Float]

    var error: String {
        if sigma > 3 { return "Distance unknown" }
        if sigma < 1 { return "Within about \(max(Int(sigma * 100), 1)) cm" }
        return String(format: "Within about %.1f m", sigma)
    }

    var hint: String {
        if sigma <= 0.3 { return "Good position. Drag on the camera to adjust it." }
        if bearings.count < 2 { return "Step a few metres sideways, then drag the pin back onto it." }
        return "Sight it from a direction with no blue line yet."
    }
}

/// An icon over a short label, big enough for thumbs on the move.
struct IconButton: View {
    var icon: Icon
    var label: String
    var action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                IconView(icon: icon)
                Text(label).font(.system(size: 14)).foregroundStyle(Paints.asphalt).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 64)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.35)
    }
}

/// The one round control: a pink disc to capture, pause bars while capturing.
struct RecordButton: View {
    var recording: Bool, started: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().strokeBorder(Paints.asphalt, lineWidth: 4)
                if recording {
                    HStack(spacing: 8) {
                        ForEach(0..<2, id: \.self) { _ in RoundedRectangle(cornerRadius: 3).frame(width: 10, height: 32) }
                    }
                } else {
                    Circle().padding(9)
                }
            }
            .foregroundStyle(Paints.surveyPink)
            .frame(width: 76, height: 76)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(recording ? "Pause capture" : started ? "Resume capture" : "Start capture")
    }
}

/// The pin seen from above, turned the same way as the map. Each blue line is a direction it has been
/// sighted from; the pink disc shrinks as the position firms up. Wide gaps show where to stand next.
struct SightingDial: View {
    var pin: SelectedPin

    var body: some View {
        Canvas { c, size in
            let m = min(size.width, size.height) / 2, rim = m - 6
            func disc(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ color: Color) {
                c.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)), with: .color(color))
            }
            disc(m, m, rim, Paints.concrete)
            disc(m, m, min(max(rim * sqrt(CGFloat(pin.sigma) / 2), 7), rim), Paints.surveyPink.opacity(0.27))
            for b in pin.bearings {
                let x = m + rim * CGFloat(sin(b)), y = m - rim * CGFloat(cos(b))
                c.stroke(Path { $0.move(to: CGPoint(x: x, y: y)); $0.addLine(to: CGPoint(x: m, y: m)) }, with: .color(Paints.waterBlue), lineWidth: 3)
                disc(x, y, 5, Paints.waterBlue)
            }
            disc(m, m, 5, Paints.surveyPink)
        }
        .frame(width: 84, height: 84)
        .accessibilityLabel("Sighted from \(pin.bearings.count) directions")
    }
}

/// A headline with a quieter line under it.
struct Readout: Equatable { var headline: String, detail: String }

/// Controls while capturing.
struct CaptureDeck: View {
    var progress: Readout, gps: Readout
    var recording: Bool, started: Bool
    /// Between captures the Finish button offers to line up the last map instead.
    var canLineUp: Bool
    var pinType: PinType
    var pickType: () -> Void = {}, record: () -> Void = {}, finish: () -> Void = {}, lineUp: () -> Void = {}

    var body: some View {
        VStack(spacing: 10) {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(progress.headline).font(.sign(28))
                    Text(progress.detail).font(.system(size: 15)).foregroundStyle(Paints.worn)
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(gps.headline).font(.sign(20))
                    Text(gps.detail).font(.system(size: 15)).foregroundStyle(Paints.worn)
                }
            }
            .monospacedDigit()
            HStack {
                IconButton(icon: Icon(pinType), label: pinType.label, action: pickType).frame(width: 124)
                    .accessibilityHint("Chooses what new pins mark")
                Spacer(minLength: 0)
                RecordButton(recording: recording, started: started, action: record)
                Spacer(minLength: 0)
                if !started && canLineUp {
                    IconButton(icon: .align, label: "Line up", action: lineUp).frame(width: 124)
                } else {
                    IconButton(icon: .check, label: "Finish", action: finish).frame(width: 124).disabled(!started)
                }
            }
        }
        .foregroundStyle(Paints.asphalt)
        .padding(EdgeInsets(top: 14, leading: 20, bottom: 8, trailing: 20))
    }
}

/// Replaces the capture controls while a pin is selected.
struct PinDeck: View {
    var pin: SelectedPin
    var type: () -> Void = {}, undo: () -> Void = {}, delete: () -> Void = {}, done: () -> Void = {}

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 14) {
                SightingDial(pin: pin)
                VStack(alignment: .leading, spacing: 4) {
                    Text(pin.name).font(.sign(24)).lineLimit(1).minimumScaleFactor(0.7)
                    Text(pin.error).font(.sign(17))
                    Text(pin.hint).font(.system(size: 15)).foregroundStyle(Paints.worn).lineLimit(2, reservesSpace: true)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 0) {
                IconButton(icon: pin.icon, label: "Type", action: type)
                IconButton(icon: .undo, label: "Undo", action: undo).disabled(!pin.canUndo)
                IconButton(icon: .delete, label: "Delete", action: delete)
                IconButton(icon: .check, label: "Done", action: done)
            }
        }
        .foregroundStyle(Paints.asphalt)
        .padding(EdgeInsets(top: 12, leading: 20, bottom: 8, trailing: 20))
        .background(.white)
    }
}

/// Large targets for choosing what the next (or selected) pin marks.
struct TypePicker: View {
    var pick: (PinType) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What are you marking?").font(.sign(20)).foregroundStyle(Paints.asphalt).padding(.leading, 8)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 3), spacing: 0) {
                ForEach(PinType.presets + [.other], id: \.self) { type in
                    IconButton(icon: Icon(type), label: type.label) { pick(type) }.frame(height: 80)
                }
            }
        }
        .padding(EdgeInsets(top: 16, leading: 12, bottom: 8, trailing: 12))
        .background(.white)
    }
}

struct ActionButton: View {
    var label: String
    var color: Color = Paints.concrete
    var ink: Color = Paints.asphalt
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label).font(.sign(18)).foregroundStyle(ink).frame(maxWidth: .infinity, minHeight: 56)
                .background(color, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }
}

/// Covers the screen while exporting, then shows what was saved.
struct ResultView: View {
    struct Finished {
        var heading: String, text: String
        var preview: CGImage?
        var files: [URL] = []
        var canLineUp = false
    }

    enum Stage {
        case working(String, percent: Int)
        case finished(Finished)
    }

    var stage: Stage
    var share: () -> Void = {}, lineUp: () -> Void = {}, done: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Paints.concrete
                if case .finished(let f) = stage, let preview = f.preview {
                    Image(decorative: preview, scale: 1).resizable().scaledToFit().padding(16)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                switch stage {
                case .working(let title, let percent):
                    Text(title).font(.sign(30))
                    ProgressView(value: Double(min(percent, 100)), total: 100).tint(Paints.surveyPink)
                    Text("Keep the app open until this finishes.").font(.system(size: 17))
                case .finished(let f):
                    Text(f.heading).font(.sign(30))
                    Text(f.text).font(.system(size: 17)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled).padding(.bottom, 10)
                    if !f.files.isEmpty { ActionButton(label: "Share files", color: Paints.surveyPink, ink: .white, action: share) }
                    if f.canLineUp { ActionButton(label: "Line up with imagery", color: Paints.asphalt, ink: .white, action: lineUp) }
                    ActionButton(label: "Done", action: done)
                }
            }
            .foregroundStyle(Paints.asphalt)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(EdgeInsets(top: 20, leading: 20, bottom: 16, trailing: 20))
        }
        .background(.white)
    }
}
