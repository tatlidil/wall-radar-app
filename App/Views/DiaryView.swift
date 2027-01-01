import SwiftUI
import Combine
import RadarKit

/// Günlük: movement, pets and guard mode in one list, newest first.
struct DiaryView: View {
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var language: LanguageStore
    let log: EventLog, pets: PetJournal
    @State private var days: [Day] = []
    @State private var building: Task<Void, Never>?
    @State private var opened: Opened?
    @State private var asksToDelete = false
    @State private var isMissing = false

    struct Day: Identifiable, Equatable, Sendable { var id: Date; var rows: [DiaryEntry] }
    private struct Opened: Identifiable { let id: UUID }

    var body: some View {
        List {
            Section {
                DiaryFilter(filter: $app.filter).listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                StoreNotice(log: log, pets: pets).listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            }
            if days.isEmpty { empty.listRowBackground(Theme.panel) }
            ForEach(days) { day in
                Section {
                    ForEach(day.rows) { entry in
                        Button { opened = Opened(id: entry.id) } label: { DiaryRow(entry: entry, language: language.current).equatable() }
                            .buttonStyle(Pressable())
                            .listRowBackground(Theme.panel).listRowSeparatorTint(Theme.line)
                    }
                } header: { Text(day.id.longDay).foregroundStyle(Theme.dim) }
            }
            if !days.isEmpty {
                Section {
                    Button(L("Tümünü sil", "Delete all")) { asksToDelete = true }.buttonStyle(.danger).listRowBackground(Theme.panel)
                        // An alert, because a dialog here would point at whatever row is near it and hide its way out.
                        .alert(L("Bütün günlük silinsin mi?", "Delete the whole log?"), isPresented: $asksToDelete) {
                            Button(L("Sil", "Delete"), role: .destructive) { app.deleteDiary() }
                            Button(L("Vazgeç", "Cancel"), role: .cancel) {}
                        } message: {
                            Text(L("Hareket, nöbet ve evcil hayvan kayıtları silinir. Geri alınamaz.", "Movement, guard and pet records are deleted. This cannot be undone."))
                        }
                } footer: {
                    Text(L("Son \(log.cap) olay yalnız bu telefonda durur.", "The last \(log.cap) events stay on this phone only.")).foregroundStyle(Theme.dim)
                }
            }
        }
        .listStyle(.insetGrouped)
        .contentMargins(.top, 8, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background(Theme.ink.ignoresSafeArea())
        .foregroundStyle(Theme.text)
        .navigationTitle(AppTab.diary.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button(L("Bir şeyi kaçırdı", "It missed something"), systemImage: "exclamationmark.bubble") { isMissing = true }
        }
        .sheet(item: $opened) { o in DiaryDetails(id: o.id, log: log, pets: pets).environmentObject(app) }
        .sheet(isPresented: $isMissing) { MissedSheet(trials: app.trials).environmentObject(app) }
        // A running event is updated twice a second, which nobody needs to see that often.
        .onReceive(log.objectWillChange.merge(with: pets.objectWillChange)
            .throttle(for: .seconds(1), scheduler: DispatchQueue.main, latest: true).receive(on: DispatchQueue.main)) { if app.tab == .diary { rebuild() } }
        .onChange(of: app.filter) { rebuild() }
        .onChange(of: app.tab, initial: true) { _, tab in if tab == .diary { rebuild() } }
        .onChange(of: language.current) { rebuild() }
        .onAppear(perform: openSheetForPicture)
    }

    /// The first list is made at once, later ones aside: a thousand rows take longer than a frame may.
    private func rebuild() {
        building?.cancel()
        let events = log.events, moments = pets.moments, filter = app.filter
        guard !days.isEmpty else { days = Self.days(events, moments, filter); return }
        building = Task {
            let new = await Task.detached(priority: .userInitiated) { Self.days(events, moments, filter) }.value
            if !Task.isCancelled, new != days { days = new }
        }
    }
    private nonisolated static func days(_ events: [HomeEvent], _ moments: [PetMoment], _ filter: DiaryEntry.Filter) -> [Day] {
        let calendar = Calendar.current
        var new: [Day] = []
        // The list is sorted, so a day ends where its first second lies later than the entry.
        for entry in DiaryEntry.list(events, moments, filter) {
            if let last = new.last, entry.start.date >= last.id { new[new.count - 1].rows.append(entry) }
            else { new.append(Day(id: calendar.startOfDay(for: entry.start.date), rows: [entry])) }
        }
        return new
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Henüz kayıt yok", "Nothing here yet")).font(.title3.weight(.medium))
            Text(emptyLine).foregroundStyle(Theme.dim)
        }.padding(.vertical, 6)
    }
    private var emptyLine: String {
        switch app.filter {
        case .pets: L("Bir miyavlama ya da havlama duyulunca, ya da ikinci telefon hayvanı görünce buraya yazılır.",
                      "A meow or a bark is written here when it is heard, or when the second phone sees the pet.")
        case .guardMode: L("Evi dinlesin açıkken olanlar buraya yazılır.", "What happens while the app guards the home is written here.")
        default: L("Ölçüm açıkken algılanan hareketler buraya yazılır. Kayıt olmaması evin boş olduğunu göstermez.",
                   "Movement detected while measuring is written here. No rows does not mean that the home was empty.")
        }
    }

    private func openSheetForPicture() {
        guard let wanted = app.wantsSheet, wanted != "why" else { return }
        app.wantsSheet = nil
        // The demo tells its story once more when its sample home is ready, with new rows.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { openSheet(wanted) }
    }
    private func openSheet(_ wanted: String) {
        if wanted == "missed" { isMissing = true }
        else if let id = log.events.first?.id ?? pets.moments.first?.id { opened = Opened(id: id) }
    }
}

/// Four buttons in a row, or a menu when the letters are large.
private struct DiaryFilter: View {
    @Binding var filter: DiaryEntry.Filter
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        if type >= .xxLarge { picker.pickerStyle(.menu).tint(Theme.calm) } else { picker.pickerStyle(.segmented) }
    }
    private var picker: some View {
        Picker(L("Göster", "Show"), selection: $filter) { ForEach(DiaryEntry.Filter.allCases) { Text($0.title).tag($0) } }
    }
}

/// `language` is part of the row, so that a change of language draws it again.
private struct DiaryRow: View, Equatable {
    let entry: DiaryEntry
    let language: AppLanguage
    @Environment(\.dynamicTypeSize) private var type
    nonisolated static func == (a: Self, b: Self) -> Bool { a.entry == b.entry && a.language == b.language }

    var body: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        layout {
            Text(entry.start.date.clock).font(.subheadline).monospacedDigit().foregroundStyle(Theme.dim)
                .frame(minWidth: 58, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if case .pet = entry { Image(systemName: "pawprint.fill").font(.footnote).foregroundStyle(Theme.dim).accessibilityHidden(true) }
                    Text(entry.headline).font(.body.weight(.medium)).foregroundStyle(entry.isStrong ? Theme.motion : Theme.text)
                }
                Text(entry.line).font(.footnote).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            }
            if !type.isAccessibilitySize { Spacer(minLength: 0) }
            if let label = entry.label {
                Image(systemName: label.icon).font(.footnote.weight(.semibold)).foregroundStyle(label == .right ? Theme.calm : Theme.dim)
                    .accessibilityLabel(label.title)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 3).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

extension TrialLabel {
    var icon: String {
        switch self { case .right: "checkmark"; case .falseAlarm: "xmark"; case .missed: "exclamationmark.bubble"; case .unsure: "questionmark" }
    }
}

private extension DiaryEntry {
    var headline: String {
        switch self {
        case .event(let e): [e.title, e.roomName].compactMap(\.self).joined(separator: ", ")
        case .pet(let m): [m.title, m.roomName].compactMap(\.self).joined(separator: ", ")
        }
    }
    var isStrong: Bool { if case .event(let e) = self { e.certain && !e.isRun } else { false } }
    var line: String {
        let span = start.date.clock == end.date.clock ? nil : "\(start.date.clock)–\(end.date.clock)"
        var parts: [String?]
        switch self {
        case .pet(let m):
            parts = [span, m.source == .sound ? L("\(m.count) kez duyuldu", "heard \(Words.count(m.count, "time"))")
                : m.duration < 1 ? L("göründü", "seen") : L("\(Words.duration(m.duration)) göründü", "in view for \(Words.duration(m.duration))")]
        case .event(let e):
            switch e.note {
            case .phoneMoved: parts = [L("evi dinlerken", "while guarding")]
            case .guardRun(let run): parts = [span, Words.duration(e.duration)] + run.remarks
            case .gap: parts = [span, Words.duration(e.duration), L("ölçüm yoktu", "no reading")]
            case nil where e.sensors.isEmpty && e.label == .missed: parts = [L("senin notun", "your note")]
            case nil: parts = [Words.duration(e.duration), Words.list(e.subjects.map(\.title)), Words.list(e.sensors.map(\.title)), e.duringGuard ? L("evi dinlerken", "while guarding") : nil]
            }
        }
        return parts.compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

// MARK: Details

private struct DiaryDetails: View {
    let id: UUID
    @ObservedObject var log: EventLog
    @ObservedObject var pets: PetJournal
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Page(L("Kayıt", "Entry")) {
                if let event = log.events.first(where: { $0.id == id }) {
                    summary(.event(event), facts: facts(event))
                    if event.note == nil, !event.sensors.isEmpty { Feedback(entry: .event(event), trials: app.trials) }
                } else if let moment = pets.moments.first(where: { $0.id == id }) {
                    summary(.pet(moment), facts: facts(moment))
                    Feedback(entry: .pet(moment), trials: app.trials)
                } else {
                    Text(L("Bu kayıt silinmiş.", "This entry was deleted.")).foregroundStyle(Theme.dim)
                }
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L("Bitti", "Done")) { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Theme.ink)
        .tint(Theme.calm)
    }

    private func summary(_ entry: DiaryEntry, facts: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(entry.headline).font(Theme.reading(30)).foregroundStyle(entry.isStrong ? Theme.motion : Theme.text).fixedSize(horizontal: false, vertical: true)
            Text("\(entry.start.date.longDay), \(entry.start.date.clock)")
            ForEach(facts, id: \.self) { Text($0).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true) }
        }.panel().accessibilityElement(children: .combine)
    }

    private func facts(_ e: HomeEvent) -> [String] {
        switch e.note {
        case .phoneMoved: return [L("Evi dinleyen telefon kıpırdadı.", "The phone that guards the home was moved.")]
        case .guardRun(let run): return [L("\(e.end.date.clock) saatine kadar, \(Words.duration(e.duration)).", "Until \(e.end.date.clock), \(Words.duration(e.duration)).")] + run.remarks
        case .gap: return [L("\(Words.duration(e.duration)) boyunca ölçüm yoktu. O sırada olanlar duyulmadı.", "No reading for \(Words.duration(e.duration)). Whatever happened then was not heard.")]
        case nil: break
        }
        if e.sensors.isEmpty { return [L("Uygulamanın kaçırdığını sen yazdın.", "You wrote down that the app missed something.")] }
        var out = [L("\(Words.duration(e.duration)) sürdü.", "Lasted \(Words.duration(e.duration)).")]
        if !e.subjects.isEmpty { out.append(L("O sırada: \(Words.list(e.subjects.map(\.title))).", "At that time: \(Words.list(e.subjects.map(\.title))).")
            + (e.sensors.contains(.camera) ? "" : L(" Hareketi onun yaptığı kesin değil.", " It may not have caused the movement."))) }
        let names = Words.list(e.sensors.map(\.title)), several = e.sensors.count > 1
        out.append(!e.certain ? L("\(names) zayıf bir işaret verdi. Hareket olmayabilir.", "\(names) gave a weak sign. It may not have been movement.")
                   : several ? L("\(names) hareketi birlikte gösterdi.", "\(names) showed the movement together.")
                   : L("Bunu yalnız \(names) gösterdi, işaret güçlüydü.", "Only \(names) showed it, and the sign was strong."))
        if e.roomName == nil { out.append(L("Yeri bilinmiyor.", "The place is not known.")) }
        if e.duringGuard { out.append(L("Evi dinlerken oldu.", "Happened while guarding.")) }
        return out
    }
    private func facts(_ m: PetMoment) -> [String] {
        m.source == .sound
            ? [L("\(m.count) kez duyuldu, son \(m.last.date.clock).", "Heard \(Words.count(m.count, "time")), last at \(m.last.date.clock)."),
               L("Mikrofon duydu. Ses bu odadan ya da dışarıdan da gelmiş olabilir.", "The microphone heard it. The sound may also have come from this room or from outside.")]
            : [L("İkinci telefonun kamerası gördü, son \(m.last.date.clock).", "The second phone’s camera saw it, last at \(m.last.date.clock).")]
    }
}

/// "Doğru · Yanlış alarm · Emin değilim", then who it was. A pet record names the animal itself.
private struct Feedback: View {
    let entry: DiaryEntry
    @ObservedObject var trials: TrialRecorder
    @EnvironmentObject private var app: AppModel
    @State private var who: TrialSubject?
    private var isMovement: Bool { if case .event = entry { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Bu kayıt doğru mu?", "Is this entry right?")).font(.headline).accessibilityAddTraits(.isHeader)
            Choices(options: [TrialLabel.right, .falseAlarm, .unsure], title: \.title, chosen: entry.label) { label in
                app.setLabel(label == entry.label ? nil : label, who: who, for: entry)
                app.confirmWithTap()
            }
            if isMovement, let label = entry.label {
                Text(L("Ne ya da kimdi?", "Who or what was it?")).font(.subheadline).foregroundStyle(Theme.dim).padding(.top, 4)
                Choices(options: TrialSubject.allCases, title: \.title, chosen: who) { w in
                    who = w
                    app.setLabel(label, who: w, for: entry)
                    app.confirmWithTap()
                }
            }
            TestDataNote(trials: trials)
        }.panel()
    }
}

/// What happens with the answer.
private struct TestDataNote: View {
    @ObservedObject var trials: TrialRecorder
    @EnvironmentObject private var app: AppModel
    var body: some View {
        Text(app.isDemo ? L("Demoda verdiğin cevap saklanmaz.", "Answers in the demo are not kept.")
            : trials.isOn ? L("Cevabın ve o dakikanın ölçüm sayıları test verisine eklenir.", "Your answer and the numbers of that minute are added to the test data.")
            : L("Cevabın yalnız bu kayıtta durur. Test verisi kapalı, Ayarlar’dan açılır.", "Your answer stays with this entry only. Test data is off; turn it on in Settings."))
            .font(.footnote).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
    }
}

/// Large buttons of which one is chosen.
struct Choices<Option: Identifiable & Equatable>: View {
    let options: [Option]
    let title: (Option) -> String
    let chosen: Option?
    let choose: (Option) -> Void
    var body: some View {
        VStack(spacing: 8) {
            ForEach(options) { o in
                let on = o == chosen
                Button { choose(o) } label: {
                    HStack {
                        Text(title(o)).fontWeight(.medium).multilineTextAlignment(.leading)
                        Spacer(minLength: 8)
                        Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? Theme.calm : Theme.dim).accessibilityHidden(true)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10).frame(minHeight: 48)
                    .background { RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.ink) }
                    .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(on ? Theme.calm : Theme.line, lineWidth: 1) }
                }
                .buttonStyle(Pressable())
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}

/// "Bir şeyi kaçırdı": said right after it happened, because only the last minute of numbers is still there.
private struct MissedSheet: View {
    @ObservedObject var trials: TrialRecorder
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var who: TrialSubject?

    var body: some View {
        NavigationStack {
            Page(L("Bir şeyi kaçırdı", "It missed something")) {
                Text(L("Az önce ne oldu da uygulama yazmadı?", "What just happened that the app did not write down?")).font(.title3.weight(.medium))
                Choices(options: TrialSubject.allCases, title: \.title, chosen: who) { who = $0 }
                Button(L("Günlüğe yaz", "Write it down")) {
                    app.noteMissed(who ?? .unknown)
                    app.confirmWithTap()
                    dismiss()
                }
                .buttonStyle(Wide()).disabled(who == nil)
                Text(app.isDemo ? L("Demoda verdiğin cevap saklanmaz.", "Answers in the demo are not kept.")
                    : trials.isOn ? L("Son bir dakikanın ölçüm sayıları da saklanır. Olaydan hemen sonra yaz.", "The numbers of the last minute are kept too. Do this right after it happened.")
                    : L("Yalnız not olarak yazılır. Test verisi açıksa son dakikanın sayıları da saklanır.", "Only the note is written. With test data on, the numbers of the last minute are kept too."))
                    .font(.footnote).foregroundStyle(Theme.dim)
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L("Vazgeç", "Cancel")) { dismiss() } } }
        }
        .presentationDetents([.large])
        .presentationBackground(Theme.ink)
        .tint(Theme.calm)
    }
}
