import Foundation
import RadarKit

/// Words for what was measured. Says "darbe" (knock), "ritim" and "adıma benzer"; never who or how far.
public enum ContactWording {
    public static func cadence(_ hz: Double) -> String { Words.number(hz) }

    public static func trend(_ t: StrengthTrend) -> String {
        switch t {
        case .stronger: L("güçleniyor", "getting stronger")
        case .weaker: L("zayıflıyor", "getting weaker")
        case .steady: L("gücü aynı", "same strength")
        }
    }

    public static func knocks(_ n: Int) -> String { L("\(n) darbe", Words.count(n, "knock")) }
    /// The number of beats that only stood out together is an estimate.
    static func beats(_ t: StepTrain) -> String { t.isFaint ? L("yaklaşık ", "about ") + knocks(t.count) : knocks(t.count) }

    /// Evidence.detail, e.g. "6 darbe, ritim 1,9 Hz, güçleniyor · köpek havlaması (ses)".
    public static func detail(_ s: ContactSnapshot, sound: HouseholdSound? = nil) -> String {
        var text: String
        if s.isTrainActive, let t = s.train, let hz = t.cadence {
            let rhythm = L("ritim \(cadence(hz)) Hz", "rhythm \(cadence(hz)) Hz")
            let source = t.isFaint ? L("çok hafif ", "very faint ") : t.isFelt ? "" : t.felt == 0 ? L("yalnız mikrofonda ", "microphone only, ")
                : L("çoğu yalnız mikrofonda, ", "mostly microphone only, ")
            text = "\(beats(t)), \(source)\(rhythm)"
            if t.isRelentless { text += L(", kesintisiz: makine ya da saat olabilir", ", never pauses: may be a machine or a clock") }
            else if t.isTooEven { text += L(", çok düzenli: makine ya da müzik olabilir", ", very even: may be a machine or music") }
            else if t.isKnownMachine { text += L(", az önceki makineyle aynı tempo", ", same pace as the machine before") }
            else if let trend = t.trend, trend != .steady { text += ", " + Self.trend(trend) }
        } else if s.isTrainActive, let t = s.train {
            text = knocks(t.count) + ", " + (t.felt == 0 ? L("yalnız mikrofonda, ", "microphone only, ") : "") + L("belirgin ritim yok", "no clear rhythm")
        } else if let one = s.impulses.last(where: { s.time - $0.time < ContactPipeline.holdTime }) {
            text = one.source == .sound ? L("Tek darbe, yalnız seste", "One knock, sound only") : L("Tek darbe", "One knock")
        } else { text = quiet(s) }
        if let sound { text += " · " + L("\(sound.title.lowercased(with: AppLanguage.current.locale)) (ses)", "\(sound.title.lowercased()) (sound)") }
        return text
    }

    /// Nothing was felt, and what that is worth here.
    static func quiet(_ s: ContactSnapshot) -> String {
        if s.isShaky {
            return L("Darbe yok, ama duvar çok titriyor: hafif adımlar kaçabilir", "No knocks, but the wall shakes a lot: light steps may be missed")
        }
        return switch s.wall {
        case .proven: L("Darbe algılanmadı", "No knocks detected")
        case .untested: L("Darbe yok. Bu duvardan adım duyulup duyulmadığı bilinmiyor", "No knocks. It is not known whether steps can be heard through this wall")
        case .failed(.weak): L("Darbe yok, ama duvar testine göre hafif adımlar kaçabilir", "No knocks, but according to the wall check light steps may be missed")
        case .failed: L("Darbe yok, ama duvar testinde adımlar da hissedilmedi", "No knocks, but in the wall check steps were not felt either")
        }
    }
}

/// The big text of the wall screen, ready to show. Changes only when a reader would notice, unlike the snapshot.
public struct ContactReadout: Sendable, Equatable {
    public enum Tone: Sendable { case off, calm, motion, unsure, problem }
    public var caption: Phrase
    public var value: Phrase
    public var note: Phrase
    public var tone: Tone
    /// Below the reading: which senses it comes from. Empty when nothing is measured.
    public var source = Phrase.empty
    /// Below the reading: what limits it right now.
    public var limit = Phrase.empty

    public init(state: SensorState, snapshot s: ContactSnapshot) {
        func make(_ caption: Phrase, _ value: Phrase, _ note: Phrase, _ tone: Tone) { (self.caption, self.value, self.note, self.tone) = (caption, value, note, tone) }
        (caption, value, note, tone) = (.empty, .empty, .empty, .off)
        let none = Phrase("Ölçüm yok", "No reading")
        switch state {
        case .idle: make(Phrase("Duvarı dinle", "Listen to the wall"), Phrase("Kapalı", "Off"),
                         Phrase("Telefonu duvara yasla, sonra başlat.", "Lean the phone on the wall, then start."), .off); return
        case .calibrating: make(Phrase("Hazırlanıyor", "Getting ready"), Phrase("Sessizliği öğreniyor", "Learning what quiet is"),
                                Phrase("Telefona dokunma, birkaç saniye kıpırdama.", "Do not touch the phone and keep still for a few seconds."), .calm); return
        case .paused(let why): make(none, Phrase("Duraklatıldı", "Paused"), why, .problem); return
        case .unavailable(let why): make(none, Phrase("Çalışmıyor", "Not working"), why, .problem); return
        case .running: break
        }
        source = s.microphoneLive ? Phrase("Kaynak: titreşim ve mikrofon", "Source: vibration and microphone") : Phrase("Kaynak: yalnız titreşim", "Source: vibration only")
        if s.isShaky {
            limit = Phrase("Duvar şu an çok titriyor. Hafif adımlar kaçabilir.", "The wall is shaking a lot right now. Light steps may be missed.")
        }
        let wall = Phrase("Duvarda", "In the wall")
        let onlySound = Phrase("Yalnız mikrofon duydu. Bu taraftan da gelmiş olabilir.", "Only the microphone heard it. It may come from this side.")
        guard let t = s.train, s.isTrainActive else {
            if let one = s.impulses.last, s.time - one.time < ContactPipeline.holdTime {
                make(wall, Phrase("Tek darbe", "One knock"), one.source == .sound ? onlySound : Phrase("Devamı gelmezse hareket sayılmaz.", "It does not count as movement unless more follow."),
                     one.source == .sound ? .off : .unsure)
                return
            }
            var note = Phrase("Darbe algılanmadı.", "No knocks detected.")
            if let t = s.train {
                // In steps of 5 s: this text need not change every second.
                let ago = max(5, Double(Int((s.time - t.end) / 5) * 5))
                note = Phrase { L("\(Words.ago(ago)): ", "\(Words.ago(ago)): ") + ContactWording.beats(t) + (t.cadence.map { ", \(ContactWording.cadence($0)) Hz" } ?? "") }
            }
            guard s.wall == .proven, !s.isShaky else {
                if s.train == nil, limit.isEmpty { note = Phrase { ContactWording.quiet(s) + "." } }
                make(wall, Phrase("Emin değilim", "Not sure"), note, .unsure)
                return
            }
            make(wall, Phrase("Sakin", "Quiet"), note, .calm)
            return
        }
        guard let hz = t.cadence else {
            let isMotion = s.motion > 0.6
            make(wall, isMotion ? Phrase("Hareket var", "Movement") : Phrase { ContactWording.knocks(t.count) },
                 t.felt == 0 ? onlySound : isMotion ? Phrase { L("\(ContactWording.knocks(t.count)), belirgin bir ritim yok.", "\(ContactWording.knocks(t.count)), no clear rhythm.") }
                 : Phrase("Belirgin bir ritim yok.", "No clear rhythm."), t.felt == 0 ? .off : isMotion ? .motion : .unsure)
            return
        }
        let pace = Phrase { ContactWording.beats(t) + L(" · dakikada ", " · ") + "\(Int((hz * 60).rounded()))" + L("", " a minute") + " · \(ContactWording.cadence(hz)) Hz" }
        func plus(_ tr: String, _ en: String) -> Phrase { Phrase(pace.turkish + "\n" + tr, pace.english + "\n" + en) }
        let rhythm = Phrase("Darbe ritmi", "A rhythm of knocks")
        if t.isMachineLike {
            make(rhythm, Phrase("Makine olabilir", "May be a machine"),
                 t.isRelentless ? plus("Hiç ara vermiyor. Makine ya da saat olabilir.", "It never pauses. It may be a machine or a clock.")
                 : t.isTooEven ? plus("Adım için fazla düzenli. Makine ya da müzik olabilir.", "Too even for steps. It may be a machine or music.")
                 : plus("Az önceki makineyle aynı tempoda.", "Same pace as the machine before."), .off)
        } else if !t.isFelt {
            make(rhythm, Phrase("Yalnız seste ritim", "Rhythm in the sound only"),
                 plus("Duvar titremedi. Bu taraftaki müzik de olabilir.", "The wall did not move. It may be music on this side."), s.motion >= 0.6 ? .motion : .off)
        } else if t.isFaint {
            make(wall, Phrase("Adıma benzer ritim", "Step-like rhythm"),
                 s.motion > 0.6 ? plus("Çok hafif. Darbeler tek tek değil, birlikte seçiliyor.", "Very faint. The beats stand out only together, not one by one.")
                 : plus("Çok hafif, emin değilim.", "Very faint, not sure."), s.motion > 0.6 ? .motion : .unsure)
        } else {
            make(wall, Phrase("Adıma benzer ritim", "Step-like rhythm"),
                 t.trend.map { t in Phrase { pace.text + " · " + ContactWording.trend(t) } } ?? pace, .motion)
        }
    }
}
