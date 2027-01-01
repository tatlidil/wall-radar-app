import Foundation
import RadarKit

public enum SonarStatus: Equatable, Sendable {
    /// Waiting to hear the phone's own chirp.
    case seekingDirectPath
    /// The phone's own chirp is not reaching the microphone (volume at zero, speaker covered).
    case directPathLost
    case phoneMoving
    /// Refilling the static-echo background after an interruption.
    case settling
    /// Learning this room's quiet level. 0...1
    case calibrating(Double)
    /// Too much of the input is clipped to trust.
    case clipping
    /// Level keeps jumping (volume buttons, something right next to the phone) or loud clicks never stop.
    case unstable
    case measuring

    public var isBlind: Bool { self != .measuring }
}

/// What the sonar knows about the strongest moving echo.
public struct SonarTarget: Equatable, Sendable {
    /// Metres from the phone.
    public var range: Double
    /// Metres per second, positive = approaching. Nil until the echo was followed long enough to tell.
    public var speed: Double?
    /// Below this the echo moves in place rather than towards or away from the phone.
    public static let walkingSpeed = 0.2

    public init(range: Double, speed: Double?) { self.range = range; self.speed = speed }
}

/// One output of `SonarProcessor`, about eight per second.
public struct SonarReading: Sendable {
    /// Seconds of audio since the processor started, from the microphone's own sample clock.
    public var time: Double
    public var status: SonarStatus
    /// Confirmed moving echo. Nil means none was found or the sonar is blind (see status).
    public var target: SonarTarget?
    /// 0...1, 0.5 is the detection threshold.
    public var motion: Double
    public var confidence: Double
    /// Moving-echo strength per distance row, dB above the calibrated quiet level. Empty while blind.
    public var profile: [Float]
    public var thresholdDB: Double
    /// Broadband noise now compared with calibration, dB.
    public var noiseRiseDB: Double
    /// Something moved during calibration, so the quiet level is a guess.
    public var calibrationDisturbed: Bool
    /// The chirp was turned up after calibration, so small things that always move are not known yet.
    public var louderThanCalibrated: Bool
    /// Metres within which a walking person would be found right now, in half metres; 0 = not even close by. An estimate from
    /// the measured noise and an assumed echo (`SonarProcessor.personEcho`). Nil while blind.
    public var reach: Double?

    public init(time: Double, status: SonarStatus, target: SonarTarget? = nil, motion: Double = 0,
                confidence: Double = 0, profile: [Float] = [], thresholdDB: Double = 10,
                noiseRiseDB: Double = 0, calibrationDisturbed: Bool = false, louderThanCalibrated: Bool = false, reach: Double? = nil) {
        self.time = time; self.status = status; self.target = target; self.motion = motion
        self.confidence = confidence; self.profile = profile; self.thresholdDB = thresholdDB
        self.noiseRiseDB = noiseRiseDB; self.calibrationDisturbed = calibrationDisturbed
        self.louderThanCalibrated = louderThanCalibrated; self.reach = reach
    }

    /// Reach at which silence speaks for a whole room.
    static let roomReach = 5.0
    /// How much of a room this silence covers, 0...1: the area grows with the square of the reach. Not knowing the reach
    /// counts as covering nothing.
    public var coverage: Double { reach.map { min(($0 / Self.roomReach) * ($0 / Self.roomReach), 1) } ?? 0 }
}

public extension SonarReading {
    /// What this reading may claim to the rest of the app. Call it only while measuring.
    /// A phone that cannot tell whether it is being moved sees its own movement as movement in the room, so then an
    /// echo is a hint and never enough by itself. Silence counts only as far as the sonar reaches.
    func evidence(at time: TimeInterval, knowsStillness: Bool, simulated: Bool) -> Evidence {
        Evidence(kind: .sonar, time: time, motion: motion, confidence: knowsStillness ? confidence : min(confidence, 0.5),
                 detail: Phrase { SonarText.detail(self) }, range: target?.range, speed: target?.speed, simulated: simulated,
                 quietConfidence: confidence * coverage)
    }
}

/// What the texts of the screen say, in the steps a reader can tell apart. Equal faces need no redraw.
public struct SonarFace: Equatable, Sendable {
    /// Rounded to 10 cm and 0.1 m/s.
    public var target: SonarTarget?
    public var reach: Double?
    public var isRough: Bool
    public var isNoisy: Bool
    public var louderThanCalibrated: Bool

    public init(_ r: SonarReading) {
        target = r.target.map { t in
            // Slower than walking reads "in place" whatever the number.
            SonarTarget(range: (t.range * 10).rounded() / 10, speed: t.speed.map { abs($0) < SonarTarget.walkingSpeed ? 0 : ($0 * 10).rounded() / 10 })
        }
        reach = r.reach; isRough = r.calibrationDisturbed; isNoisy = r.noiseRiseDB > 6; louderThanCalibrated = r.louderThanCalibrated
    }
}

/// Wording in both languages, kept here so it can be tested without a screen.
public enum SonarText {
    public static func metres(_ v: Double) -> String { Words.number(v) }
    /// "2", "1,5": the reach is no exact number and does not look like one.
    static func about(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : Words.number(v) }

    public static func movement(_ t: SonarTarget) -> String {
        guard let s = t.speed else { return L("yönü henüz belli değil", "direction not known yet") }
        if abs(s) < SonarTarget.walkingSpeed { return L("yerinde hareket", "moving in place") }
        return (s > 0 ? L("yaklaşıyor", "coming closer") : L("uzaklaşıyor", "moving away")) + " \(metres(abs(s)))\u{00A0}" + L("m/sn", "m/s")
    }

    public static func detail(_ r: SonarReading) -> String {
        guard let t = r.target else { return quiet(reach: r.reach) }
        return "\(metres(t.range)) m, \(movement(t))"
    }

    /// Silence, and as far as it goes.
    public static func quiet(reach: Double?) -> String {
        switch reach {
        case nil: L("Hareket yok", "No movement")
        case 0?: L("Şu an yakındaki hareketi bile duyamaz", "Cannot even hear movement close by right now")
        case let r?: L("Yaklaşık \(about(r)) m içinde hareket yok", "No movement within about \(about(r)) m")
        }
    }

    /// How far it hears right now, for a person and for smaller ones.
    public static func reach(_ r: Double) -> String {
        guard r > 0 else {
            return L("Şu an yakını bile duyamıyor. Ses gücünü ya da telefonun sesini artır.", "Right now it cannot even hear what is close by. Turn up the loudness or the phone’s volume.")
        }
        return L("Şu an yürüyen bir insanı tahminen \(about(r)) m’ye kadar duyar, kedi ya da köpeği daha yakından.",
                 "Right now it hears a walking person up to about \(about(r)) m away (estimate), a cat or dog only closer.")
    }

    /// What to tell the user while blind. Nil when measuring or calibrating.
    public static func pauseReason(_ s: SonarStatus) -> String? {
        switch s {
        case .measuring, .calibrating, .seekingDirectPath: nil
        case .directPathLost: L("Telefon kendi sesini duymuyor. Ses tuşuyla sesi biraz aç, hoparlörü kapatma.", "The phone does not hear its own sound. Turn the volume up a little and keep the speaker free.")
        case .phoneMoving: L("Telefon hareket ediyor. Sabit bir yere koy.", "The phone is moving. Put it somewhere steady.")
        case .settling: L("Yeniden dinliyor. Telefona dokunma.", "Listening again. Do not touch the phone.")
        case .clipping: L("Mikrofona fazla ses geliyor. Sesi kıs.", "Too much sound reaches the microphone. Turn it down.")
        case .unstable: L("Çok gürültü var ya da ses seviyesi değişiyor. Telefonun önünü boş bırak.", "Too noisy, or the volume keeps changing. Keep the space in front of the phone free.")
        }
    }
}
