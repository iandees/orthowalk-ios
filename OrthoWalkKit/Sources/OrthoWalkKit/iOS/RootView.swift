#if os(iOS)
import SwiftUI

/// The whole app.
public struct RootView: View {
    @State private var model = CaptureModel()
    @State private var confirming = false
    @State private var sharing: [URL]?
    @State private var newName = ""
    @Environment(\.scenePhase) private var phase

    public init() {}

    public var body: some View {
        // Laid out so that no control ever covers the camera or the map.
        VStack(spacing: 0) {
            Surface(view: model.surface)
                .overlay(alignment: .bottom) { emptyMap }
                .ignoresSafeArea(edges: .top)
                .overlay(alignment: .top) { banner }
                .overlay(alignment: .bottom) {
                    if model.picking { TypePicker { model.pick($0) } } else { toast }
                }
            deck
        }
        .background(.white)
        .overlay { covers }
        // White status bar text over the camera, black over yellow and white.
        .preferredColorScheme(model.banner == nil && model.result == nil && model.align == nil ? .dark : .light)
        .confirmationDialog("Finish this capture?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Finish") { model.finish() }
            Button("Keep going", role: .cancel) {}
        } message: {
            Text("The map and pins are saved to the Files app. You can't add to this capture afterwards.")
        }
        .alert("Name it, if you like", isPresented: $model.naming) {
            TextField("Such as manhole or gate", text: $newName)
            Button("Save name") { model.name(newName); newName = "" }
            Button("Skip", role: .cancel) { newName = "" }
        }
        .sheet(isPresented: Binding { sharing != nil } set: { if !$0 { sharing = nil } }) { ShareSheet(files: sharing ?? []) }
        .onChange(of: phase, initial: true) { old, new in
            if new == .active { model.resume() } else if old == .active { model.pause() }
        }
    }

    @ViewBuilder private var emptyMap: some View {
        if model.status.squareMeters == 0 {
            Text("The map builds here as you walk.\nPinch to zoom.")
                .font(.system(size: 17)).foregroundStyle(Paints.worn).multilineTextAlignment(.center)
                .containerRelativeFrame(.horizontal)
                .padding(.bottom, 90)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var banner: some View {
        if let text = model.banner {
            Text(text).font(.sign(20)).foregroundStyle(Paints.asphalt).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(EdgeInsets(top: 10, leading: 20, bottom: 14, trailing: 20))
                .background(Paints.safetyYellow, ignoresSafeAreaEdges: .top)
                .onTapGesture {
                    if model.needsSettings, let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
        }
    }

    @ViewBuilder private var toast: some View {
        if let text = model.toast {
            Text(text).font(.system(size: 15)).foregroundStyle(.white).multilineTextAlignment(.center)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Paints.asphalt, in: RoundedRectangle(cornerRadius: 12))
                .padding(16)
                .allowsHitTesting(false)
        }
    }

    /// Both decks are always laid out, so the map never jumps when one replaces the other.
    private var deck: some View {
        let pin = model.status.selected
        return ZStack(alignment: .bottom) {
            CaptureDeck(
                progress: model.progress, gps: model.gps, recording: model.recording, started: model.started, canLineUp: model.lastMap != nil,
                pinType: model.pinType, pickType: { model.picking.toggle() }, record: { model.toggleRecording() },
                finish: { confirming = true }, lineUp: { model.openAlign() }
            )
            .opacity(pin == nil ? 1 : 0)
            .accessibilityHidden(pin != nil)
            PinDeck(
                pin: pin ?? SelectedPin(name: "Pin", icon: .other, sigma: 1, canUndo: false, bearings: []),
                type: { model.picking.toggle() }, undo: { model.undoPin() }, delete: { model.deletePin() }, done: { model.deselectPin() }
            )
            .opacity(pin == nil ? 0 : 1)
            .allowsHitTesting(pin != nil)
            .accessibilityHidden(pin == nil)
        }
    }

    @ViewBuilder private var covers: some View {
        if let align = model.align {
            AlignView(model: align, cancel: { model.closeAlign() }, save: { model.saveAligned() })
        } else if let stage = model.result {
            ResultView(
                stage: stage,
                share: { if case .finished(let f) = stage { sharing = f.files } },
                lineUp: { model.openAlign() }, done: { model.closeResult() }
            )
        }
    }
}

private struct Surface: UIViewRepresentable {
    var view: CaptureSurface
    func makeUIView(context: Context) -> CaptureSurface { view }
    func updateUIView(_ view: CaptureSurface, context: Context) {}
}

private struct ShareSheet: UIViewControllerRepresentable {
    var files: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: files, applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
