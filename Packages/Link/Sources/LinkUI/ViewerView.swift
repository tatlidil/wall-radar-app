#if os(iOS)
import SwiftUI
import ARKit
import RadarKit
import LinkCore

struct ViewerView: View {
    @ObservedObject var engine: LinkEngine
    @Environment(\.scenePhase) private var scenePhase
    @State private var fromAbove = false
    @State private var confirmUnpair = false
    @ScaledMetric(relativeTo: .largeTitle) private var readingSize = 40

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.gutter) {
                reading
                if engine.isNetworkDenied { SettingsButton() }
                if engine.state == .idle { PanelButton(title: L("Başlat", "Start"), isMain: true) { engine.start() } }
                if needsPairing { PairingPanel(engine: engine) }
                if engine.isConnected {
                    if let frame = engine.roomFrame, engine.state == .running { room(frame) }
                    AlignmentPanel(engine: engine)
                    if let status = engine.status { facts(status) }
                }
                footer
            }
            .padding(Theme.gutter)
        }
        .onAppear { engine.start() }
        // Back from Settings, for example: whatever was fixed there is tried at once.
        .onChange(of: scenePhase) { _, phase in if phase == .active { engine.start() } }
    }

    private var needsPairing: Bool {
        !engine.isNetworkDenied && (engine.pairing == nil || engine.needsNewCode || engine.memory.refusal != nil || engine.otherPhoneFound)
    }

    private var reading: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Kaynak: oda telefonunun kamerası", "Source: the room phone’s camera")).font(.footnote).foregroundStyle(Theme.dim)
            switch engine.state {
            case .running:
                Text(engine.roomFrame.map(ViewerReading.summary) ?? "").font(Theme.reading(readingSize)).minimumScaleFactor(0.6)
                if engine.roomFrame?.subjects.isEmpty ?? true, engine.roomFrame?.unplaced.isEmpty ?? true {
                    Text(L("Kameranın görmediği köşelerde biri olabilir.", "Somebody may be where the camera cannot see.")).font(.subheadline).foregroundStyle(Theme.dim)
                }
                if engine.status?.light == .dim { Text(L("Oda loş, gözden kaçan olabilir.", "The light is low, the camera may miss something.")).font(.subheadline).foregroundStyle(Theme.motion) }
            case .paused(let reason), .unavailable(let reason):
                Text(reason.text).font(.title2.weight(.medium)).foregroundStyle(Theme.dim)
            case .idle, .calibrating:
                Text(L("Kapalı", "Off")).font(.title2.weight(.medium)).foregroundStyle(Theme.dim)
            }
        }
        .panel()
        .accessibilityElement(children: .combine)
    }

    private func room(_ frame: SubjectFrame) -> some View {
        // Ages are drawn against the newest frame; the engine removes subjects that are too old.
        let now = Date().timeIntervalSinceReferenceDate
        return VStack(alignment: .leading, spacing: 12) {
            Picker(L("Görünüş", "View"), selection: $fromAbove) { Text(L("Karşıdan", "Front")).tag(false); Text(L("Üstten", "Above")).tag(true) }.pickerStyle(.segmented)
            Group { if fromAbove { PlanView(frame: frame, now: now) } else { FrontView(frame: frame, now: now) } }.frame(height: 240)
            ForEach(frame.subjects) { item in
                FactRow(name: item.tracked.subject.title, value: ViewerReading.metres(ViewerReading.distance(item, in: frame)) + ", " + SubjectStyle.note(item, now: now),
                        color: SubjectStyle.color(item, now: now))
            }
            ForEach(Array(frame.unplaced.enumerated()), id: \.offset) { _, item in FactRow(name: item.subject.title, value: item.reason.text, color: Theme.dim) }
            if !frame.subjects.isEmpty { Text(L("Uzaklıklar oda telefonuna göre.", "Distances are from the room phone.")).font(.caption).foregroundStyle(Theme.dim) }
        }
        .panel()
    }

    private func facts(_ status: NodeStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(engine.pairing.map(\.roomName).flatMap { $0.isEmpty ? nil : $0 } ?? L("Oda telefonu", "Room phone")).font(.headline)
            FactRow(name: L("Işık", "Light"), value: status.light.text, color: status.light == .ok ? Theme.text : Theme.motion)
            FactRow(name: L("Zemin", "Floor"), value: status.floor.text, color: status.floor == .found ? Theme.text : Theme.motion)
            FactRow(name: L("Isınma", "Heat"), value: status.heat.text, color: status.heat == .normal ? Theme.text : Theme.motion)
            FactRow(name: L("Bakma hızı", "Looks"), value: L("saniyede \(Int(status.analysisRate.rounded())) kez", "\(Int(status.analysisRate.rounded())) per second"))
        }
        .panel()
    }

    private var footer: some View {
        VStack(spacing: 10) {
            if engine.pairing != nil { PanelButton(title: L("Eşlemeyi kaldır", "Remove pairing")) { confirmUnpair = true } }
            PanelButton(title: L("Bu telefonun görevini değiştir", "Change this phone’s role")) { engine.choose(nil) }
        }
        .alert(L("Eşleme kaldırılsın mı?", "Remove the pairing?"), isPresented: $confirmUnpair) {
            Button(L("Kaldır", "Remove"), role: .destructive) { engine.unpair() }
            Button(L("Vazgeç", "Cancel"), role: .cancel) {}
        } message: {
            Text(L("Yeniden bağlanmak için oda telefonundaki kodu tekrar girmen gerekir.", "To connect again you will have to enter the room phone’s code."))
        }
    }
}

private struct PairingPanel: View {
    @ObservedObject var engine: LinkEngine
    @State private var chosen: UUID?
    @State private var text = ""
    @State private var problem: Phrase?

    private var node: DiscoveredNode? { engine.nodes.first { $0.id == chosen } ?? engine.nodes.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if engine.memory.refusal != nil, engine.memory.saved != nil, !engine.needsNewCode {
                Text(L("Kayıtlı kodun duruyor. Yeniden dene ya da oda telefonunda yazan kodu gir.",
                       "Your saved code is still here. Try it again or enter the code shown on the room phone.")).font(.subheadline).foregroundStyle(Theme.dim)
                PanelButton(title: L("Kayıtlı kodla yeniden dene", "Try the saved code again")) { engine.retrySaved() }
            }
            Text(L("Oda telefonuna bağlan", "Connect to the room phone")).font(.headline)
            if engine.otherPhoneFound {
                Text(L("Bu, eşleştiğin oda telefonu değil. Yeni kod tutana kadar eski eşleme silinmez.",
                       "This is not the room phone you are paired with. The old pairing stays until the new code works."))
                    .font(.subheadline).foregroundStyle(Theme.dim)
            }
            if engine.nodes.isEmpty {
                Text(L("Öbür telefonda Duvar’ı aç, “Oda telefonu”nu seçip kamerayı başlat. İki telefonda da Wi-Fi ve Bluetooth açık olsun.",
                       "Open Duvar on the other phone, choose “Room phone” and start the camera. Wi-Fi and Bluetooth must be on on both phones."))
                    .font(.subheadline).foregroundStyle(Theme.dim)
            } else {
                if engine.nodes.count > 1 {
                    Picker(L("Telefon", "Phone"), selection: Binding(get: { node?.id }, set: { chosen = $0 })) { ForEach(engine.nodes) { Text($0.name).tag(Optional($0.id)) } }
                }
                Text(L("Oda telefonunda yazan 12 haneli kodu gir.", "Enter the 12 characters shown on the room phone.")).font(.subheadline).foregroundStyle(Theme.dim)
                TextField("XXXX-XXXX-XXXX", text: $text)
                    .font(.system(.title3, design: .monospaced)).textInputAutocapitalization(.characters).autocorrectionDisabled()
                    .keyboardType(.asciiCapable).submitLabel(.go).onSubmit(connect)
                    .padding(12).background(Theme.ink, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityLabel(L("Eşleme kodu", "Pairing code"))
                if let problem { Text(problem.text).font(.subheadline).foregroundStyle(Theme.warn) }
                PanelButton(title: engine.isPairing ? L("Bağlanıyor", "Connecting") : L("Bağlan", "Connect"), isMain: true, action: connect).disabled(engine.isPairing)
            }
        }
        .panel()
    }

    private func connect() {
        guard let node, !engine.isPairing else { return }
        do {
            let code = try PairingCode(parsing: text)
            problem = nil; text = ""
            engine.pair(with: node, code: code)
        } catch PairingCode.ParseError.wrongLength(let count) {
            problem = Phrase("Kod 12 haneli, \(count) hane girdin.", "The code has 12 characters, you entered \(count).")
        }
        catch PairingCode.ParseError.badCharacter(let character) {
            problem = Phrase("Kodda “\(character)” olmaz. Bir daha bak.", "The code never has “\(character)”. Look again.")
        }
        catch { problem = Phrase("Bir harf yanlış görünüyor. Bir daha bak.", "One character looks wrong. Look again.") }
    }
}

/// Getting both phones to agree on one origin, needed only for drawing over the wall.
private struct AlignmentPanel: View {
    @ObservedObject var engine: LinkEngine
    @StateObject private var aim = SessionAim()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Duvarın üstünde göster", "Show on the wall")).font(.headline)
            switch engine.alignment {
            case .none where !engine.viewerHasScan:
                note(L("Bunun için önce Röntgen ekranında evi tara.", "For this, scan the home on the X-ray screen first."))
            case .none:
                note(L("Bunun için iki telefonun aynı yeri bilmesi gerekir.", "For this, both phones have to know the same place."))
                choices
            case .sendingMap(let progress):
                note(L("Oda taraması gönderiliyor", "Sending the scan"))
                ProgressView(value: progress).tint(Theme.calm).accessibilityLabel(L("Gönderilen tarama", "Scan sent"))
            case .waitingForRoomPhone:
                note(L("Tarama ulaştı. Oda telefonunu elinde tut, taramada gördüğün yerleri göster. Odayı tanıyınca burada yazar.",
                       "The scan has arrived. Hold the room phone and show it places you scanned. This text changes when it knows the room."))
                giveUp
            case .searching:
                note(L("Oda telefonu yeniden başladı, taramada yerini arıyor. Uzun sürerse onu eline al ve odayı göster.",
                       "The room phone has restarted and is finding its place in the scan. If it takes long, pick it up and show it the room."))
                giveUp
            case .mark: marking
            case .done(let manual):
                note(manual ? L("İki nokta ile eşlendi. Oda telefonunu yerinden oynatabilirsin, kamerası açık kaldıkça yerini bilir.",
                                "Aligned with two points. You can move the room phone; it knows its place as long as its camera stays on.")
                            : L("Oda telefonu odayı tanıdı.", "The room phone knows the room."))
                PanelButton(title: L("Yeniden eşle", "Align again")) { engine.cancelAlignment() }
            case .failed(let reason):
                Text(reason.text).font(.subheadline).foregroundStyle(Theme.warn)
                choices
            }
        }
        .panel()
    }

    private func note(_ text: String) -> some View { Text(text).font(.subheadline).foregroundStyle(Theme.dim) }

    @ViewBuilder private var giveUp: some View {
        PanelButton(title: L("Tanımadı, iki nokta ile eşle", "Not working, align with two points")) { engine.beginMarking() }
        PanelButton(title: L("Vazgeç", "Cancel")) { engine.cancelAlignment() }
    }

    @ViewBuilder private var choices: some View {
        PanelButton(title: L("Oda taramasını gönder", "Send the scan"), isMain: true) { engine.sendMap() }
        PanelButton(title: L("İki nokta ile eşle", "Align with two points")) { engine.beginMarking() }
    }

    @ViewBuilder private var marking: some View {
        note(L("Yerde, en az bir metre arayla iki nokta seç. Kapı eşiğinin iki ucu iyi olur. İki telefonla da aynı noktaları aynı sırayla işaretle.",
               "Choose two points on the floor, at least one metre apart. The two ends of a doorway are good. Mark the same points in the same order with both phones."))
        AimView(image: aim.image)
            .onAppear { engine.onViewerCameraWanted?(true); aim.follow(engine) }
            .onDisappear { aim.stop(); engine.onViewerCameraWanted?(false) }
        if let problem = aim.problem { Text(problem.text).font(.subheadline).foregroundStyle(Theme.warn) }
        else if !aim.isReady { Text(aim.advice?.text ?? L("Kamera açılıyor.", "The camera is starting.")).font(.subheadline) }
        if engine.viewerPoints.count < 2 {
            PanelButton(title: L("\(engine.viewerPoints.count + 1). noktayı işaretle", "Mark point \(engine.viewerPoints.count + 1)"), isMain: true) { if let point = aim.mark() { engine.addViewerPoint(point) } }
                .disabled(!aim.isReady).opacity(aim.isReady ? 1 : 0.45)
        }
        FactRow(name: L("Bu telefon", "This phone"), value: L("\(engine.viewerPoints.count) / 2 nokta", "\(engine.viewerPoints.count) of 2 points"))
        FactRow(name: L("Oda telefonu", "Room phone"), value: engine.roomPoints == nil ? L("bekleniyor", "waiting") : L("2 / 2 nokta", "2 of 2 points"))
        PanelButton(title: L("Vazgeç", "Cancel")) { engine.cancelAlignment() }
    }
}

/// Reads the shell's AR camera for aiming. Polls `currentFrame`, so the session's delegate stays with its owner.
@MainActor private final class SessionAim: ObservableObject {
    @Published private(set) var image: CGImage?
    @Published private(set) var problem: Phrase?
    /// The phone knows where it is in the scan, so a point can be marked.
    @Published private(set) var isReady = false
    @Published private(set) var advice: Phrase?
    private weak var engine: LinkEngine?
    private var world: ViewerWorld? { engine?.viewerWorldProvider?() }
    private var timer: Timer?
    private var isRendering = false
    private let renderer = PreviewRenderer()

    func follow(_ engine: LinkEngine) {
        stop()
        self.engine = engine
        let timer = Timer(timeInterval: 1 / 12, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() { timer?.invalidate(); timer = nil; image = nil; isReady = false; problem = nil; engine = nil }

    func mark() -> SIMD3<Float>? {
        guard let now = world, now.isAligned, let frame = now.session?.currentFrame, case .normal = frame.camera.trackingState else { problem = FloorMark.Problem.notReady.advice; return nil }
        let k = frame.camera.intrinsics, size = frame.camera.imageResolution
        let camera = CameraView(cameraToWorld: frame.camera.transform, focal: SIMD2(k.columns.0.x, k.columns.1.y), centre: SIMD2(k.columns.2.x, k.columns.2.y),
                                imageSize: SIMD2(Float(size.width), Float(size.height)), turn: ImageTurn.upright(cameraToWorld: frame.camera.transform))
        switch FloorMark.point(camera: camera, floor: Floor.choose(from: frame.anchors.compactMap(FloorCandidate.init), cameraY: camera.position.y)) {
        case .success(let point): problem = nil; return point
        case .failure(let failure): problem = failure.advice; return nil
        }
    }

    private struct Box: @unchecked Sendable { let buffer: CVPixelBuffer; let renderer: PreviewRenderer }

    private func tick() {
        let now = world
        let ready = now?.isAligned ?? false
        if ready != isReady { isReady = ready; problem = nil }
        if now?.advice != advice { advice = now?.advice }
        guard !isRendering, let buffer = now?.session?.currentFrame?.capturedImage else { return }
        isRendering = true
        let box = Box(buffer: buffer, renderer: renderer)
        Task {
            let image = await Task.detached { box.renderer.render(box.buffer) }.value
            isRendering = false
            if timer != nil { self.image = image }
        }
    }
}

extension UnplacedSubject.Reason {
    var text: String {
        switch self {
        case .noFloor: L("görünüyor, zemin henüz bulunmadı", "in view, floor not found yet")
        case .feetHidden: L("görünüyor, ayakları gizli", "in view, feet hidden")
        case .tooFar: L("görünüyor, ölçmek için çok uzak", "in view, too far to measure")
        case .notTracking: L("görünüyor, telefon yerini arıyor", "in view, the phone is finding its place")
        }
    }
}
extension NodeStatus.Light {
    var text: String { switch self { case .ok: L("yeterli", "good"); case .dim: L("loş", "low"); case .dark: L("karanlık", "dark") } }
}
extension NodeStatus.Heat {
    var text: String {
        switch self {
        case .normal: L("yok", "none")
        case .warm: L("ılık", "warm")
        case .hot: L("sıcak, yavaşladı", "hot, slowed down")
        case .critical: L("çok sıcak, durdu", "too hot, stopped")
        }
    }
}
extension NodeStatus.Floor {
    var text: String { switch self { case .missing: L("bulunamadı", "not found"); case .guessed: L("tahmini", "estimated"); case .found: L("bulundu", "found") } }
}
#endif
