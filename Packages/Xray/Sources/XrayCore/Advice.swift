import Foundation
import RadarKit

/// What the AR session reports, reduced to what the texts depend on.
public enum TrackingNow: Sendable, Equatable {
    case starting, normal, relocalising, tooFast, tooFewFeatures, lost
}

public struct Advice: Sendable, Equatable {
    public var title: Phrase
    public var hint: Phrase
    /// Offer retry and rescan.
    public var failed: Bool
    public init(_ title: Phrase, _ hint: Phrase, failed: Bool = false) { self.title = title; self.hint = hint; self.failed = failed }
}

public enum Advisor {
    /// After this long without a match the app stops asking for patience.
    public static let giveUp: TimeInterval = 45

    public enum Light: Sendable, Equatable { case similar, darker, brighter }
    /// ARKit reports about 1000 for a well lit room. A factor of about 2.5 is a lamp on or off.
    public static func light(now: Float?, scan: Float?) -> Light {
        guard let now, let scan, scan > 0, now > 0 else { return .similar }
        return now < scan / 2.5 ? .darker : now > scan * 2.5 ? .brighter : .similar
    }

    /// Texts until the phone recognises the scanned home.
    public static func relocalising(_ elapsed: TimeInterval, tracking: TrackingNow, lightNow: Float?, lightScan: Float?) -> Advice {
        let light = light(now: lightNow, scan: lightScan)
        let looking = Phrase("Yer aranıyor", "Finding your place"), failed = Phrase("Ev tanınmadı", "Home not recognised")
        if elapsed > giveUp {
            switch light {
            case .darker: return Advice(failed, Phrase("Tarama sırasında ışık daha fazlaydı. Lambaları aç, sonra yeniden dene.",
                                                       "There was more light during the scan. Turn on the lights, then try again."), failed: true)
            case .brighter: return Advice(failed, Phrase("Tarama sırasında ışık daha azdı. Perdeyi kapat, sonra yeniden dene.",
                                                         "There was less light during the scan. Close the curtains, then try again."), failed: true)
            case .similar: return Advice(failed, Phrase("Taramaya başladığın yere geç ve yeniden dene. Eşyalar çok değiştiyse evi yeniden tara.",
                                                        "Go to where you started the scan and try again. If the furniture has changed a lot, scan the home again."), failed: true)
            }
        }
        if tracking == .tooFast { return Advice(looking, Phrase("Telefonu daha yavaş gezdir.", "Move the phone more slowly.")) }
        if light == .darker { return Advice(looking, Phrase("Işık taramadakinden az. Lambaları aç.", "There is less light than during the scan. Turn on the lights.")) }
        if tracking == .tooFewFeatures {
            return Advice(looking, Phrase("Boş duvara değil, mobilyalara ve köşelere tut.", "Point at furniture and corners, not at a bare wall."))
        }
        if light == .brighter, elapsed > 10 {
            return Advice(looking, Phrase("Işık taramadakinden fazla. Perdeyi biraz kapat.", "There is more light than during the scan. Close the curtains a little."))
        }
        if elapsed > 15 {
            return Advice(looking, Phrase("Taramaya başladığın yere geç, odayı oradan yavaşça göster.", "Go to where you started the scan and slowly show the room from there."))
        }
        return Advice(looking, Phrase("Telefonu taradığın odanın mobilyalarına tut, yavaşça gezdir.", "Point the phone at the furniture of a scanned room and move it slowly."))
    }

    /// While scanning. nil when nothing needs fixing.
    /// - Parameter isHot: the phone is about to slow down. Losing its place comes first: that is over in a moment.
    public static func scanning(tracking: TrackingNow, light: Float?, isHot: Bool = false) -> Advice? {
        let lost = Phrase("Yer kaybedildi", "Lost its place")
        switch tracking {
        case .starting: return Advice(Phrase("Başlıyor", "Starting"), Phrase("Telefonu yavaşça sağa sola gezdir.", "Slowly move the phone left and right."))
        case .tooFast: return Advice(Phrase("Çok hızlı", "Too fast"), Phrase("Daha yavaş yürü.", "Walk more slowly."))
        case .tooFewFeatures:
            return Advice(Phrase("Ayrıntı az", "Too little detail"), (light ?? 1000) < 300 ? lowLight
                : Phrase("Duvardan biraz uzaklaş, eşyaları da göster.", "Step back from the wall and show the furniture too."))
        case .relocalising: return Advice(lost, Phrase("Az önce taradığın yere dön ve orada bekle.", "Go back to where you just scanned and wait there."))
        case .lost: return Advice(lost, Phrase("Az önce taradığın yere dön.", "Go back to where you just scanned."))
        case .normal: break
        }
        return isHot ? Advice(Phrase("Telefon ısındı", "The phone is hot"),
                              Phrase("Taramayı şimdi bitir. Daha gezeceksen önce ara ver, telefon soğusun.",
                                     "Finish the scan now. If there is more to walk, take a break first and let the phone cool down.")) : nil
    }

    /// While looking through the wall: tracking has been poor for a moment.
    public static func drifting(tooFast: Bool, light: Float?) -> Advice {
        Advice(Phrase("Yer kayıyor", "Position is drifting"), tooFast ? Phrase("Telefonu yavaş hareket ettir.", "Move the phone slowly.")
            : (light ?? 1000) < 300 ? lowLight : Phrase("Boş duvardan biraz uzaklaş.", "Step back from the bare wall."))
    }
    private static let lowLight = Phrase("Işık az. Lambaları aç.", "There is little light. Turn on the lights.")

    /// "27 Aralık 22:15" · "27 December 22:15"
    public static func date(_ t: TimeInterval, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = AppLanguage.current.locale; f.timeZone = timeZone; f.dateFormat = "d MMMM HH:mm"
        return f.string(from: Date(timeIntervalSinceReferenceDate: t))
    }
    /// The line that stands on every picture drawn from the scan.
    public static func stamp(_ t: TimeInterval, simulated: Bool, timeZone: TimeZone = .current) -> String {
        simulated ? L("Örnek ev, gerçek tarama değil", "Sample home, not a real scan")
            : L("Tarama: \(date(t, timeZone: timeZone)), canlı değil", "Scan: \(date(t, timeZone: timeZone)), not live")
    }
}
