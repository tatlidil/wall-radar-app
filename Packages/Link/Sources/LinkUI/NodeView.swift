#if os(iOS)
import SwiftUI
import RadarKit
import LinkCore

/// The room phone's own screen. The camera runs only while this is on screen, and the screen says so.
struct NodeView: View {
    @ObservedObject var engine: LinkEngine
    @StateObject private var node = NodeController()
    @Environment(\.scenePhase) private var scenePhase
    @State private var isDimmed = false
    @State private var normalBrightness: CGFloat?
    @State private var confirmNewCode = false
    @ScaledMetric(relativeTo: .title) private var codeSize = 30

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.gutter) {
                switch node.phase {
                case .off: off
                case .preparing: Text(L("Hazırlanıyor", "Getting ready")).font(.title3).foregroundStyle(Theme.dim).panel()
                case .blocked(let reason):
                    Text(reason.text).foregroundStyle(Theme.warn).panel()
                    if reason == NodeController.cameraDenied { SettingsButton() }
                    off
                case .running: running
                }
            }
            .padding(Theme.gutter)
        }
        .fullScreenCover(isPresented: $isDimmed) { DimView(node: node, wake: { isDimmed = false }) }
        .onChange(of: isDimmed) { _, _ in applyScreen() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { node.suspend() }
            if phase == .active { node.resume() }
            applyScreen()
        }
        .onChange(of: node.phase) { _, phase in
            // After a trip to the background the phone returns to its dimmed state by itself; a stop ends it.
            if phase == .off, scenePhase == .active { isDimmed = false }
            if case .blocked = phase { isDimmed = false }
            applyScreen()
        }
        .onAppear { node.onWillStart = { [engine] in engine.onNodeWillStart?() } }
        .onDisappear { if !isDimmed { node.stop(); restoreBrightness() } }
    }

    private var off: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Oda telefonu", "Room phone")).font(.title3.weight(.semibold))
            Text(L("Başlatınca bu telefonun kamerası açılır ve bağlı telefona odadaki insan, kedi ya da köpeğin yerini bildirir. Görüntü bu telefondan çıkmaz, kaydedilmez.",
                   "When started, this phone’s camera turns on and tells the connected phone where a person, cat or dog is. The picture never leaves this phone and is not saved."))
                .font(.subheadline).foregroundStyle(Theme.dim)
            TextField(L("Oda adı (ör. Salon)", "Room name (e.g. Living room)"), text: $node.roomName)
                .padding(12).background(Theme.ink, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            PanelButton(title: L("Kamerayı başlat", "Start the camera"), isMain: true) { node.start() }
            PanelButton(title: L("Bu telefonun görevini değiştir", "Change this phone’s role")) { node.forgetMap(); engine.choose(nil) }
        }
        .panel()
    }

    @ViewBuilder private var running: some View {
        CameraBanner(node: node)
        if let code = node.code, node.viewerName == nil {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("Diğer telefonda bu kodu gir", "Enter this code on the other phone")).font(.subheadline).foregroundStyle(Theme.dim)
                Text(code.display).font(.system(size: codeSize, weight: .medium, design: .monospaced)).minimumScaleFactor(0.5).lineLimit(1)
                    .accessibilityLabel(L("Kod: ", "Code: ") + code.symbols.map(String.init).joined(separator: " "))
                // The other phone lists room phones by these characters when there is more than one.
                Text(L("Bu telefon listede \(DiscoveredNode.tag(DeviceIdentity.id)) diye görünür.", "This phone is listed as \(DiscoveredNode.tag(DeviceIdentity.id))."))
                    .font(.caption).foregroundStyle(Theme.dim)
            }
            .panel()
        }
        VStack(alignment: .leading, spacing: 12) {
            AimView(image: node.preview)
            Text(advice).font(.body)
            if let progress = node.mapProgress { ProgressView(L("Oda taraması geliyor", "Receiving the scan"), value: progress).tint(Theme.calm) }
            if node.status.position == .relocalising {
                PanelButton(title: L("Taramayı bırak, iki nokta ile eşle", "Drop the scan, align with two points")) { node.dropMap() }
            }
            if node.viewerWantsPoints || !node.markedPoints.isEmpty { points }
        }
        .panel()
        VStack(alignment: .leading, spacing: 10) {
            FactRow(name: L("Zemin", "Floor"), value: node.status.floor.text, color: node.status.floor == .found ? Theme.text : Theme.motion)
            FactRow(name: L("Işık", "Light"), value: node.status.light.text, color: node.status.light == .ok ? Theme.text : Theme.motion)
            FactRow(name: L("Isınma", "Heat"), value: node.status.heat.text)
            FactRow(name: L("Şu an görünen", "In view now"), value: "\(node.seenCount)")
        }
        .panel()
        PanelButton(title: L("Yerine koydum, ekranı karart", "It is in place, dim the screen"), isMain: true) { isDimmed = true }
        PanelButton(title: L("Durdur", "Stop")) { node.stop() }
        PanelButton(title: L("Yeni kod oluştur", "Make a new code")) { confirmNewCode = true }
            .alert(L("Yeni kod oluşturulsun mu?", "Make a new code?"), isPresented: $confirmNewCode) {
                Button(L("Oluştur", "Make"), role: .destructive) { node.makeNewCode() }
                Button(L("Vazgeç", "Cancel"), role: .cancel) {}
            } message: { Text(L("Bağlı telefonun yeni kodu girmesi gerekir.", "The connected phone will have to enter the new code.")) }
    }

    @ViewBuilder private var points: some View {
        if node.markedPoints.count < 2 {
            Text(L("Diğer telefonla seçtiğin iki noktayı aynı sırayla işaretle. Artı işaretini noktanın üstüne getir.",
                   "Mark the two points you chose with the other phone, in the same order. Put the cross on the point.")).font(.subheadline).foregroundStyle(Theme.dim)
            if let problem = node.markProblem { Text(problem.text).font(.subheadline).foregroundStyle(Theme.warn) }
            PanelButton(title: L("\(node.markedPoints.count + 1). noktayı işaretle", "Mark point \(node.markedPoints.count + 1)"), isMain: true) { node.markPoint() }
        } else {
            Text(L("İki nokta işaretlendi.", "Two points marked.")).font(.subheadline).foregroundStyle(Theme.calm)
            PanelButton(title: L("Noktaları sil", "Delete the points")) { node.clearPoints() }
        }
    }

    private var advice: String {
        switch node.status.camera {
        case .starting: return L("Kamera açılıyor.", "The camera is starting.")
        case .interrupted: return L("Kamera başka bir şey için durdu. O bitince sürer.", "The camera stopped for something else. It goes on when that is over.")
        case .tooHot: return L("Telefon çok ısındı, kamera durdu. Şarjdan çıkar ve serin bir yere koy.", "The phone is too hot, the camera has stopped. Unplug it and put it somewhere cool.")
        case .denied: return NodeController.cameraDenied.text
        case .unsupported, .failed: return L("Kamera çalışmadı. Durdurup yeniden başlat.", "The camera did not work. Stop and start again.")
        case .running: break
        }
        if node.status.light == .dark { return L("Oda karanlık, kamera göremiyor. Bir ışık aç.", "The room is dark, the camera cannot see. Turn on a light.") }
        switch node.status.position {
        case .searching: return L("Telefonu elinde tut, odayı yavaşça göster.", "Hold the phone and slowly show it the room.")
        case .relocalising: return L("Diğer telefonda taradığın yerleri göster. Tanıyınca burada yazar.", "Show it the places you scanned with the other phone. This text changes when it knows the room.")
        case .local, .shared: break
        }
        switch node.status.floor {
        case .missing: return L("Kamerayı yere doğru tut ve yavaşça gezdir.", "Point the camera at the floor and move it slowly.")
        case .guessed: return L("Zemini biraz daha göster, henüz emin değil.", "Show a little more of the floor, it is not sure yet.")
        case .found: return L("Hazır. Telefonu yerin de göründüğü, sabit bir yere koy ve şarja tak.", "Ready. Put the phone somewhere steady where it also sees the floor, and plug it in.")
        }
    }

    // MARK: Screen brightness

    private var screen: UIScreen? { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first }

    /// The preview is drawn only while somebody can see it. Dark only while dimmed, in front and running; everywhere else the user's own brightness comes back.
    private func applyScreen() {
        node.setPreview(node.phase == .running && !isDimmed && scenePhase == .active)
        if isDimmed, scenePhase == .active, node.phase == .running {
            if normalBrightness == nil { normalBrightness = screen?.brightness }
            screen?.brightness = 0.02
        } else { restoreBrightness() }
    }
    private func restoreBrightness() { if let normalBrightness { screen?.brightness = normalBrightness }; normalBrightness = nil }
}

private struct CameraBanner: View {
    @ObservedObject var node: NodeController
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(node.status.camera == .running ? L("Kamera açık", "Camera on") : L("Kamera şu an durdu", "Camera stopped for now"), systemImage: node.status.camera == .running ? "video.fill" : "video.slash.fill")
                .font(.title3.weight(.semibold)).foregroundStyle(node.status.camera == .running ? Theme.motion : Theme.dim)
            Text(node.viewerName.map { L("Bağlı: ", "Connected: ") + ($0.isEmpty ? L("Telefon", "Phone") : $0) } ?? L("Bağlı telefon yok", "No phone connected")).font(.body)
            if let notice = node.notice { Text(notice.text).font(.subheadline).foregroundStyle(Theme.warn) }
        }
        .panel()
        .accessibilityElement(children: .combine)
    }
}

/// Black, but never pretending to be off: camera, connection and stop stay readable.
private struct DimView: View {
    @ObservedObject var node: NodeController
    let wake: () -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea().contentShape(Rectangle()).onTapGesture(perform: wake)
                .accessibilityLabel(L("Ekranı aç", "Light up the screen")).accessibilityAddTraits(.isButton)
            // Moves a little every minute so the letters do not burn into an OLED screen left on for days.
            TimelineView(.periodic(from: .now, by: 60)) { timeline in
                let step = Int(timeline.date.timeIntervalSinceReferenceDate / 60)
                VStack(alignment: .leading, spacing: 20) {
                    CameraBanner(node: node)
                    PanelButton(title: L("Ekranı aç", "Light up the screen"), action: wake)
                    PanelButton(title: L("Durdur", "Stop")) { node.stop() }
                }
                .offset(x: CGFloat(step % 5 - 2) * 4, y: CGFloat(step / 5 % 9 - 4) * 12)
            }
            .padding(28)
        }
        .foregroundStyle(Theme.text)
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
    }
}
#endif
