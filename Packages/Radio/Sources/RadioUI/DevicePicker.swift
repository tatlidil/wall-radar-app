#if os(iOS)
import SwiftUI
import UIKit
import RadarKit
import RadioCore

/// "Bu benim": picks own devices, names them and puts them in rooms.
struct DevicePicker: View {
    @ObservedObject var engine: RadioEngine
    let live: RadioLive
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var showOthers = false
    /// Chosen, but known to work badly: asked once more.
    @State private var doubtful: RadioCandidate?

    var body: some View {
        let new = live.candidates.filter { engine.book.emitter($0.id) == nil }
        let strong = new.filter(\.suggested), others = new.filter { !$0.suggested }
        NavigationStack {
            List {
                if let problem = engine.bluetoothProblem {
                    Section {
                        Text(problem.text).foregroundStyle(Theme.warn)
                        if engine.isBluetoothDenied, let url = URL(string: UIApplication.openSettingsURLString) {
                            Link(L("Ayarlar’ı aç", "Open Settings"), destination: url).foregroundStyle(Theme.calm)
                        }
                    }
                    .listRowBackground(Theme.panel)
                }
                if !engine.book.emitters.isEmpty {
                    Section(L("Senin cihazların", "Your devices")) {
                        ForEach(engine.book.emitters) { e in
                            NavigationLink { DeviceEditor(engine: engine, emitter: e) } label: {
                                VStack(alignment: .leading) {
                                    Text(e.title)
                                    Text(engine.book.room(e.roomID)?.name ?? L("Oda seçilmedi", "No room chosen")).font(.footnote).foregroundStyle(Theme.dim)
                                    if e.renewals > 0 {
                                        Text(L("Kimliği değişiyor, adından tanınıyor", "Changes its identifier, recognised by its name")).font(.footnote).foregroundStyle(Theme.warn)
                                    }
                                }
                            }
                        }
                        .onDelete { $0.map { engine.book.emitters[$0].id }.forEach(engine.remove) }
                    }
                    .listRowBackground(Theme.panel)
                }
                Section {
                    if strong.isEmpty { Text(L("Güçlü sinyalli, adı olan cihaz henüz duyulmadı.", "No strong device with a name heard yet.")).foregroundStyle(Theme.dim) }
                    ForEach(strong) { row($0) }
                } header: { Text(L("Yakındaki güçlü cihazlar", "Strong devices nearby")) } footer: {
                    Text(L("Yerinden oynamayan ve duvarın arkasında kalan cihazları seç. Komşunun cihazı da görünebilir, yalnız tanıdıklarını işaretle.",
                           "Choose devices that stay where they are and stand behind the wall. A neighbour’s device may show up too, so mark only those you know."))
                }
                .listRowBackground(Theme.panel)
                if !others.isEmpty {
                    Section {
                        DisclosureGroup(L("Diğerleri (\(others.count))", "Others (\(others.count))"), isExpanded: $showOthers) { ForEach(others) { row($0) } }
                    } footer: { Text(L("Seçmediğin cihazlar kaydedilmez.", "Devices you do not choose are not saved.")) }
                    .listRowBackground(Theme.panel)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.ink)
            .foregroundStyle(Theme.text)
            .navigationTitle(L("Cihazlar", "Devices")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L("Bitti", "Done")) { dismiss() } } }
            .alert(L("Yine de seçilsin mi?", "Choose it anyway?"), isPresented: Binding(get: { doubtful != nil }, set: { if !$0 { doubtful = nil } }), presenting: doubtful) { c in
                Button(L("Yine de seç", "Choose anyway")) { engine.claim(c) }
                Button(L("Vazgeç", "Cancel"), role: .cancel) {}
            } message: { Text(RadioWording.warning($0)) }
        }
        .tint(Theme.calm)
        .preferredColorScheme(.dark)
        .onAppear { engine.startPicking() }
        .onDisappear { engine.stopPicking() }
    }

    private func row(_ c: RadioCandidate) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(c.name)
                Text(RadioWording.note(c.note) ?? "−\(-c.rssi) dBm").font(.footnote.monospacedDigit()).foregroundStyle(Theme.dim)
            }
            Spacer()
            Button(L("Bu benim", "This is mine")) { if c.isDoubtful { doubtful = c } else { engine.claim(c) } }
                .buttonStyle(.bordered).foregroundStyle(Theme.calm)
                .accessibilityLabel(L("\(c.name), bu benim", "\(c.name), this is mine"))
        }
    }
}

private struct DeviceEditor: View {
    @ObservedObject var engine: RadioEngine
    @State var emitter: RadioEmitter
    @State private var newRoom = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    var body: some View {
        Form {
            Section(L("Ad", "Name")) {
                TextField(L("Ad", "Name"), text: $emitter.label)
                Text(L("Yayınladığı ad: \(emitter.advertisedName)", "Name it broadcasts: \(emitter.advertisedName)")).font(.footnote).foregroundStyle(Theme.dim)
            }
            .listRowBackground(Theme.panel)
            Section(L("Hangi odada?", "In which room?")) {
                choice(L("Belirtme", "Not set"), id: nil)
                ForEach(engine.rooms) { choice($0.name, id: $0.id) }
                HStack {
                    TextField(L("Yeni oda", "New room"), text: $newRoom).onSubmit(addRoom)
                    Button(L("Ekle", "Add"), action: addRoom).foregroundStyle(canAdd ? Theme.calm : Theme.dim).disabled(!canAdd)
                }
            }
            .listRowBackground(Theme.panel)
            Section { Button(L("Bu cihazı bırak", "Stop using this device"), role: .destructive) { engine.remove(emitter.id); dismiss() }.foregroundStyle(Theme.warn) }
                .listRowBackground(Theme.panel)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.ink)
        .navigationTitle(emitter.title).navigationBarTitleDisplayMode(.inline)
        // Only what is edited here: the identifier may have changed meanwhile.
        .onChange(of: emitter) { _, e in if engine.book.emitter(e.id) != nil { engine.save(e) } }
        .onChange(of: engine.book.emitter(emitter.id) == nil) { _, isGone in
            guard isGone else { return }
            if let same = engine.book.emitters.first(where: { $0.advertisedName == emitter.advertisedName && $0.label == emitter.label && $0.roomID == emitter.roomID && $0.renewals == emitter.renewals + 1 }) { emitter = same } else { dismiss() }
        }
    }

    private var canAdd: Bool { !newRoom.trimmingCharacters(in: .whitespaces).isEmpty }

    private func choice(_ name: String, id: UUID?) -> some View {
        Button { emitter.roomID = id } label: {
            HStack {
                Text(name).foregroundStyle(Theme.text)
                Spacer()
                if emitter.roomID == id { Image(systemName: "checkmark").foregroundStyle(Theme.calm) }
            }
        }
        .accessibilityAddTraits(emitter.roomID == id ? .isSelected : [])
        .swipeActions { if let id { Button(L("Sil", "Delete"), role: .destructive) { engine.removeRoom(id); if emitter.roomID == id { emitter.roomID = nil } } } }
    }

    private func addRoom() {
        if let r = engine.addRoom(newRoom) { emitter.roomID = r.id; newRoom = "" }
    }
}
#endif
