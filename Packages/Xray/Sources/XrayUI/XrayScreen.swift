#if os(iOS)
import SwiftUI
import RadarKit
import XrayCore

public struct XrayScreen: View {
    @ObservedObject var engine: XrayEngine
    @State private var naming = false
    @State private var asksCancel = false
    @State private var asksDelete = false
    @State private var asksRescan = false
    @State private var asksDiscard = false
    @State private var renaming: Room?
    @State private var newName = ""
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var type

    public init(engine: XrayEngine) { self.engine = engine }

    public var body: some View {
        ZStack {
            Theme.ink.ignoresSafeArea()
            switch engine.phase {
            case .loading: ProgressView(L("Tarama açılıyor", "Opening the scan")).tint(Theme.dim).foregroundStyle(Theme.dim)
            case .noScan: intro
            case .map: map
            case .scanning, .scanPaused: scanning
            case .saving: ProgressView(L("Kaydediliyor. Uygulamayı kapatma.", "Saving. Do not close the app.")).tint(Theme.dim).foregroundStyle(Theme.text)
            case .locating, .looking: looking
            }
        }
        .foregroundStyle(Theme.text)
        .onAppear { engine.prepareDrawing() }
        .onDisappear { engine.stop() }
        .sheet(isPresented: $naming) { RoomPicker(engine: engine) }
        // Alerts, because a dialog on iPhone hides its way out.
        .alert(L("Bu tarama silinsin mi?", "Delete this scan?"), isPresented: $asksCancel) {
            Button(L("Taramayı bırak", "Give up the scan"), role: .destructive) { engine.cancelScan() }
            Button(L("Devam et", "Go on"), role: .cancel) {}
        } message: {
            Text(engine.hasScan ? L("Eski kayıtlı tarama kalır.", "The old saved scan stays.") : L("Şimdiye kadar taradıkların silinir.", "Everything scanned so far is deleted."))
        }
        .alert(L("Yarım kalan tarama silinsin mi?", "Delete the unfinished scan?"), isPresented: $asksDiscard) {
            Button(L("Sil", "Delete"), role: .destructive) { engine.discardUnfinished() }
            Button(L("Vazgeç", "Cancel"), role: .cancel) {}
        } message: { Text(L("Geri alınamaz.", "This cannot be undone.")) }
        .alert(L("Evi yeniden tara", "Scan the home again"), isPresented: $asksRescan) {
            Button(L("Yeni taramaya başla", "Start a new scan")) { engine.beginScan() }
            Button(L("Vazgeç", "Cancel"), role: .cancel) {}
        } message: {
            let old = engine.hasScan ? L("Eski tarama, yenisi kaydedilince silinir.", "The old scan is deleted once the new one is saved.") : nil
            let half = engine.unfinished == nil ? nil : L("Yarım kalan tarama hemen silinir.", "The unfinished scan is deleted right away.")
            Text([old, half].compactMap { $0 }.joined(separator: " "))
        }
        .alert(L("Oda adı", "Room name"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(L("Oda adı", "Room name"), text: $newName)
            Button(L("Kaydet", "Save")) { if let r = renaming { engine.rename(r.id, to: newName) } }
            Button(L("Vazgeç", "Cancel"), role: .cancel) {}
        }
    }

    // MARK: No scan

    private var intro: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                leftover
                Text(L("Önce evi tara", "Scan the home first")).font(.title2.weight(.semibold))
                VStack(alignment: .leading, spacing: 14) {
                    step(1, L("Işıkları aç.", "Turn on the lights."))
                    step(2, L("Duvarın iki yanındaki odaları da yavaşça dolaş. Duvarları, zemini ve eşyaları göster.",
                              "Walk slowly through the rooms on both sides of the wall. Show the walls, the floor and the furniture."))
                    step(3, L("Her odada dur ve “Bu odadayım” düğmesine dokun.", "Stop in every room and tap “I am in this room”."))
                    step(4, L("Başladığın yere dön ve bitir.", "Go back to where you started and finish."))
                }
                .panel()
                Text(L("Tarama o anki eşyayı kaydeder. İnsan ya da hayvan göstermez. İnternete gönderilmez.",
                       "The scan keeps the furniture as it stands now. It does not show people or animals. It is not sent to the internet."))
                    .font(.footnote).foregroundStyle(Theme.dim)
                notices
                PrimaryButton(L("Taramaya başla", "Start scanning")) { if engine.unfinished == nil { engine.beginScan() } else { asksRescan = true } }
            }
            .padding(Theme.gutter)
        }
    }
    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(n)").font(.system(.headline, design: .rounded)).foregroundStyle(Theme.calm).frame(minWidth: 18)
            Text(text)
        }
        .accessibilityElement(children: .combine)
    }

    /// A walk that was cut short when the app was closed.
    @ViewBuilder private var leftover: some View {
        if case .draft(let time, let rooms)? = engine.unfinished, !engine.simulated {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Yarım kalan tarama", "Unfinished scan")).font(.title3.weight(.semibold))
                    Text(([Advisor.date(time)] + (rooms.isEmpty ? [] : [Words.list(rooms)])).joined(separator: ", "))
                    Text(L("Devam etmek için taradığın odalardan birinde dur.", "To go on, stand in one of the rooms you scanned.")).foregroundStyle(Theme.dim)
                }
                .accessibilityElement(children: .combine)
                PrimaryButton(L("Yarım kalan taramaya devam et", "Continue the unfinished scan")) { engine.continueUnfinished() }
                Button(L("Yarım kalanı sil", "Delete the unfinished scan")) { asksDiscard = true }.frame(minHeight: 44).foregroundStyle(Theme.warn)
            }
            .panel()
        }
    }

    @ViewBuilder private var notices: some View {
        if case .unavailable(let why) = engine.state {
            VStack(alignment: .leading, spacing: 10) {
                Text(why.text)
                if why == XrayEngine.cameraDenied {
                    Button(L("Ayarlar’ı aç", "Open Settings")) { if let u = URL(string: UIApplication.openSettingsURLString) { openURL(u) } }
                        .foregroundStyle(Theme.calm)
                }
            }
            .panel()
        }
        if let p = engine.problem { Text(p.text).foregroundStyle(Theme.warn).panel() }
    }

    // MARK: Map

    /// The plan takes the space the controls leave; with very large text it keeps a fixed height and the page scrolls.
    @ViewBuilder private var map: some View {
        if type.isAccessibilitySize { ScrollView { mapPage(planHeight: 340) } } else { mapPage(planHeight: nil) }
    }
    private func mapPage(planHeight: CGFloat?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            XrayMapView(engine: engine, planHeight: planHeight)
            leftover
            notices
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(engine.mappedRooms) { r in
                        Button { newName = r.room.name; renaming = r.room } label: { Chip(r.room.name) }
                            .accessibilityHint(L("Adını değiştir", "Change its name"))
                    }
                }
            }
            if !engine.simulated {
                PrimaryButton(L("Duvarın arkasına bak", "Look behind the wall")) { engine.look() }
                HStack {
                    Button(L("Yeniden tara", "Scan again")) { asksRescan = true }
                    Spacer()
                    Button(L("Taramayı sil", "Delete the scan"), role: .destructive) { asksDelete = true }.foregroundStyle(Theme.warn)
                }
                .frame(minHeight: 44).foregroundStyle(Theme.calm)
                .alert(L("Kayıtlı tarama silinsin mi?", "Delete the saved scan?"), isPresented: $asksDelete) {
                    Button(L("Sil", "Delete"), role: .destructive) { engine.deleteScan() }
                    Button(L("Vazgeç", "Cancel"), role: .cancel) {}
                } message: {
                    Text(engine.unfinished == nil
                        ? L("Plan ve oda adları da silinir. Geri alınamaz.", "The plan and the room names are deleted too. This cannot be undone.")
                        : L("Plan, oda adları ve yarım kalan tarama da silinir. Geri alınamaz.",
                            "The plan, the room names and the unfinished scan are deleted too. This cannot be undone."))
                }
            }
        }
        .padding(Theme.gutter)
    }

    // MARK: Camera

    /// The drawing is prepared when this screen opens; the first time after an install that takes a moment.
    private var camera: some View {
        ZStack {
            switch engine.drawing {
            case .ready(let renderer): XrayCameraView(engine: engine, renderer: renderer).ignoresSafeArea().transition(.opacity)
            case .failed: Text(L("Görüntü başlatılamadı. Uygulamayı kapatıp aç.", "The picture could not be started. Close the app and open it again.")).padding(32)
            case .idle, .preparing: ProgressView().tint(Theme.dim)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeOut(duration: 0.2), value: engine.isDrawingReady)
    }

    // MARK: Scanning

    private var scanning: some View {
        ZStack {
            camera
            VStack(spacing: 12) {
                HStack(alignment: .top) {
                    RoundButton("xmark", L("Taramayı bırak", "Give up the scan")) { asksCancel = true }
                    Spacer()
                    if let plan = engine.plan, !plan.isEmpty {
                        PlanCanvas(plan: plan, pose: engine.pose, names: false)
                            .frame(width: 130, height: 170)
                            .background(Theme.ink.opacity(0.85), in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
                            .accessibilityLabel(L("Şimdiye kadar taranan plan", "The plan scanned so far"))
                    }
                }
                Spacer()
                VStack(alignment: .leading, spacing: 12) {
                    guidance
                    if !engine.mappedRooms.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) { ForEach(engine.mappedRooms) { Chip($0.room.name) } }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(L("İşaretlenen odalar: ", "Marked rooms: ") + engine.rooms.map(\.name).joined(separator: ", "))
                    }
                    if engine.phase == .scanPaused {
                        if engine.canSaveAgain {
                            PrimaryButton(L("Yeniden kaydet", "Save again")) { engine.saveAgain() }
                            Button(L("Taramaya devam et", "Go on scanning")) { engine.resumeScan() }.frame(minHeight: 44).foregroundStyle(Theme.calm)
                        } else {
                            PrimaryButton(L("Taramaya devam et", "Go on scanning")) { engine.resumeScan() }
                        }
                    } else {
                        if engine.advice?.failed == true { PrimaryButton(L("Yeniden dene", "Try again")) { engine.retryLook() } }
                        HStack(spacing: 10) {
                            PrimaryButton(L("Bu odadayım", "I am in this room")) { naming = true }.disabled(engine.pose == nil)
                            Button { engine.finishScan() } label: {
                                Text(L("Bitir", "Finish")).font(.body.weight(.semibold)).padding(.horizontal, 20).frame(minHeight: 50)
                                    .background(Theme.line, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
                            }
                            .disabled(!canFinish).opacity(canFinish ? 1 : 0.45)
                            .accessibilityHint(canFinish ? "" : L("Önce en az bir oda işaretle", "Mark at least one room first"))
                        }
                        Button(L("Ara ver", "Take a break")) { engine.stop() }.frame(minHeight: 44).foregroundStyle(Theme.calm)
                    }
                }
                .padding(Theme.gutter)
                .background(Theme.panel.opacity(0.94), in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
            }
            .padding(12)
        }
    }
    private var canFinish: Bool { !engine.mappedRooms.isEmpty && engine.mapReady && engine.scannedFaces > 500 }

    private var guidance: some View {
        let (title, hint): (String, String) = {
            if engine.phase == .scanPaused { return (L("Tarama durdu", "The scan has paused"), engine.problem?.text ?? L("Kaldığın odaya dön ve devam et.", "Go back to the room where you stopped and go on.")) }
            if let a = engine.advice { return (a.title.text, a.hint.text) }
            if let p = engine.problem { return (L("Dikkat", "Attention"), p.text) }
            switch engine.mappedRooms.count {
            case 0: return (L("Bu odayı tara", "Scan this room"),
                            L("Duvarları ve zemini göster. Sonra odanın ortasında “Bu odadayım” düğmesine dokun.",
                              "Show the walls and the floor. Then stand in the middle and tap “I am in this room”."))
            case 1: return (L("Şimdi duvarın öbür yanına geç", "Now go to the other side of the wall"),
                            L("Kapıdan yavaşça geç. O odayı da tara ve işaretle.", "Go slowly through the door. Scan and mark that room too."))
            default: return engine.mapReady ? (L("Bitirebilirsin", "You can finish"), L("Başladığın yere dön, sonra “Bitir” düğmesine dokun.", "Go back to where you started, then tap “Finish”."))
                : (L("Biraz daha gezdir", "A little more"), L("Başladığın odayı bir kez daha göster.", "Show the room where you started once more."))
            }
        }()
        return VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title3.weight(.semibold))
            Text(hint).foregroundStyle(Theme.dim)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Looking

    private var looking: some View {
        ZStack {
            camera
            VStack(spacing: 12) {
                HStack(alignment: .top) {
                    RoundButton("xmark", L("Kamerayı kapat", "Close the camera")) { engine.closeCamera() }
                    Spacer()
                    if let plan = engine.plan {
                        TimelineView(.animation(minimumInterval: 0.1, paused: engine.live.isEmpty(at: XrayEngine.now))) { _ in
                            let now = XrayEngine.now
                            PlanCanvas(plan: plan, tints: engine.live.tints(at: now), seen: engine.live.seen(at: now), pose: engine.pose, names: false)
                        }
                        .frame(width: 110, height: 150)
                        .background(Theme.ink.opacity(0.85), in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
                        .accessibilityHidden(true)
                    }
                }
                Spacer()
                VStack(alignment: .leading, spacing: 8) {
                    reading
                    if let s = engine.stamp {
                        Text(s).font(.footnote.weight(.medium)).foregroundStyle(engine.simulated ? Theme.warn : Theme.dim)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.gutter)
                .background(Theme.panel.opacity(0.94), in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
            }
            .padding(12)
        }
    }

    @ViewBuilder private var reading: some View {
        if let a = engine.advice {
            VStack(alignment: .leading, spacing: 4) {
                Text(a.title.text).font(.title3.weight(.semibold))
                Text(a.hint.text).foregroundStyle(Theme.dim)
            }
            .accessibilityElement(children: .combine)
            if a.failed {
                HStack(spacing: 10) {
                    PrimaryButton(L("Yeniden dene", "Try again")) { engine.retryLook() }
                    Button(L("Haritaya dön", "Back to the map")) { engine.closeCamera() }.frame(minHeight: 44).foregroundStyle(Theme.calm)
                }
            }
        } else if let d = engine.aim.wallDistance {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(Self.metres(d)).font(Theme.reading(40))
                    Text(L("duvara", "to the wall")).foregroundStyle(Theme.dim)
                }
                Text(behind)
                if engine.mismatch {
                    Text(L("Ölçülen mesafe taramadan farklı. Kapı açılmış ya da eşya yer değiştirmiş olabilir.",
                           "The measured distance differs from the scan. A door may be open or furniture may have moved."))
                        .font(.footnote).foregroundStyle(Theme.warn)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L("Duvara \(Self.metres(d)).", "\(Self.metres(d)) to the wall.") + " \(behind)"
                + (engine.mismatch ? L(" Ölçülen mesafe taramadan farklı.", " The measured distance differs from the scan.") : ""))
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Duvara doğru tut", "Point at the wall")).font(.title3.weight(.semibold))
                Text(L("Telefonu dik tut, duvarın karşısında dur.", "Hold the phone upright and stand facing the wall.")).foregroundStyle(Theme.dim)
            }
            .accessibilityElement(children: .combine)
        }
    }
    private var behind: String {
        guard engine.aim.scannedBehind else { return L("Bu duvarın arkası taranmadı.", "The area behind this wall was not scanned.") }
        guard let id = engine.aim.roomBehind, let r = engine.mappedRooms.first(where: { $0.id == id }) else { return L("Arkada: adsız alan", "Behind it: unnamed area") }
        return L("Arkada: \(r.room.name)", "Behind it: \(r.room.name)")
    }
    static func metres(_ d: Float) -> String { Words.number(Double(d)) + " m" }
}

// MARK: Pieces

private struct RoomPicker: View {
    @ObservedObject var engine: XrayEngine
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    private var usual: [String] {
        [L("Salon", "Living room"), L("Yatak odası", "Bedroom"), L("Çocuk odası", "Children’s room"), L("Mutfak", "Kitchen"),
         L("Koridor", "Hallway"), L("Banyo", "Bathroom"), L("Çalışma odası", "Study")]
    }

    var body: some View {
        NavigationStack {
            List {
                if !engine.mappedRooms.isEmpty {
                    Section {
                        ForEach(engine.mappedRooms) { r in
                            Button(r.room.name) { mark(r.room) }
                                .swipeActions { Button(L("Sil", "Delete"), role: .destructive) { engine.removeMark(r.id) } }
                        }
                    } header: { Text(L("Aynı odanın başka bir köşesi", "Another corner of the same room")) } footer: { Text(L("Uzun ya da köşeli odada iki yerde işaretle.", "Mark a long or bent room in two places.")) }
                }
                Section(L("Yeni oda", "New room")) {
                    ForEach(usual.filter { n in !engine.rooms.contains { $0.name == n } }, id: \.self) { n in Button(n) { mark(Room(name: n)) } }
                    HStack {
                        TextField(L("Başka bir ad", "Another name"), text: $name).submitLabel(.done).onSubmit(add)
                        Button(L("Ekle", "Add"), action: add).disabled(trimmed.isEmpty)
                    }
                }
            }
            .foregroundStyle(Theme.text)
            .scrollContentBackground(.hidden).background(Theme.ink)
            .navigationTitle(L("Hangi odadasın?", "Which room are you in?")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L("Vazgeç", "Cancel")) { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func add() { if !trimmed.isEmpty { mark(Room(name: trimmed)) } }
    private func mark(_ r: Room) { engine.markRoom(r); dismiss() }
}

private struct PrimaryButton: View {
    let title: String, action: () -> Void
    @Environment(\.isEnabled) private var enabled
    init(_ title: String, action: @escaping () -> Void) { self.title = title; self.action = action }
    var body: some View {
        Button(action: action) {
            Text(title).font(.body.weight(.semibold)).foregroundStyle(Theme.ink)
                .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 50)
                .background(Theme.calm, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
        }
        .opacity(enabled ? 1 : 0.45)
    }
}
private struct RoundButton: View {
    let symbol: String, label: String, action: () -> Void
    init(_ symbol: String, _ label: String, action: @escaping () -> Void) { self.symbol = symbol; self.label = label; self.action = action }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.body.weight(.semibold)).frame(width: 44, height: 44)
                .background(Theme.panel.opacity(0.94), in: Circle())
        }
        .accessibilityLabel(label)
    }
}
private struct Chip: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.subheadline).padding(.horizontal, 12).padding(.vertical, 8)
            .background(Theme.line, in: Capsule())
    }
}
#endif
