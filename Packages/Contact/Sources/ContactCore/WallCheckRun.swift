import Foundation
import RadarKit

/// One wall check from putting the phone down to the result. Pure: measurements and time come from outside, on the clock of
/// `ContactSnapshot.time`, so that the whole course can be tested without a phone.
public struct WallCheckRun: Sendable, Equatable {
    public enum Step: Int, Sendable, CaseIterable {
        /// The phone is being put in its place.
        case place
        /// Learning what quiet is.
        case learning
        case knocks
        /// Reading what comes next; the user starts the countdown.
        case briefing
        /// The user walks to the other side.
        case travel
        case walk
        case still
        case result
    }
    /// Why the walk has to be done again. Nobody was at the screen, so it is told on return.
    public enum Interruption: Sendable, Equatable { case moved, noData, left }

    /// One knock or step, felt, heard or both.
    public struct Beat: Sendable, Equatable, Identifiable {
        public var time: Double
        public var isFelt: Bool
        public var isHeard: Bool
        /// Stood out only together with its neighbours.
        public var isFaint = false
        public var id: Double { time }
    }
    /// Is everything there that a check needs?
    public struct Readiness: Sendable, Equatable {
        public var isStill = false
        public var hasVibration = false
        /// nil = still being opened.
        public var hasMicrophone: Bool?
        public var isLyingFlat = false
        public init() {}
    }

    public static let knocksAsked = 3
    public static let walkSeconds = 20.0, stillSeconds = 20.0
    /// Nobody next door stops on the second, so the first steps after the walk count neither as steps nor as strays.
    static let settling = 4.0
    /// Shorter than this proves nothing about standing still.
    static let shortestStill = 8.0
    /// An impulse is reported this late, a faint rhythm a little later still.
    static let lateness = 1.0
    static let patience = 20.0

    public private(set) var step = Step.place
    public private(set) var interruption: Interruption?
    public private(set) var readiness = Readiness()
    /// Of `learning`, 0...1.
    public private(set) var progress = 0.0
    public private(set) var beats: [Beat] = []
    /// Seconds to get to the other side.
    public var travel: Double
    /// The phone was moved after the knocks began; quiet is learned again and the check goes on where it was.
    public private(set) var isLearningAgain = false
    /// The three knocks take long: something does not get through.
    public private(set) var isWaitingLong = false
    public let isDemo: Bool

    private let id = UUID()
    private var now = 0.0
    private var stepStart: Double?
    private var stillSince: Double?
    private var knocksDone: Double?
    /// Felt, heard and at most `knocksAsked`; fixed when the knocks are over.
    private var knocked: (felt: Int, heard: Int) = (0, 0)
    private var hasKnocked = false
    private var silentSince: Double?
    private var stillEnd: Double?
    private var walkStart = 0.0
    private var quietEnergy = 0.0, quietCount = 0, peak = 0.0
    private var flatIsFine = false

    public init(travel: Double = 15, isDemo: Bool = false) { self.travel = travel; self.isDemo = isDemo }

    public static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.now == b.now && a.step == b.step && a.beats == b.beats && a.readiness == b.readiness && a.travel == b.travel
            && a.interruption == b.interruption && a.isWaitingLong == b.isWaitingLong
    }

    // MARK: What the user does

    /// The phone lies on the floor on purpose.
    public mutating func acceptLyingFlat() { flatIsFine = true }
    /// Knocks do not get through, or there are enough of them.
    public mutating func skipKnocks() { if step == .knocks { finishKnocks() } }
    public mutating func repeatKnocks() {
        guard step == .knocks || step == .briefing else { return }
        hasKnocked = false; knocked = (0, 0); beats = []; go(.knocks)
    }
    /// Begins the countdown.
    public mutating func start() { if step == .briefing, interruption == nil { go(.travel) } }
    /// Walks once more; the knocks stay.
    public mutating func repeatWalk() {
        guard step.rawValue >= Step.travel.rawValue || interruption != nil else { return }
        interruption = nil; beats.removeAll { $0.time >= walkStart }; stillEnd = nil; peak = 0; silentSince = nil
        go(.learning)
    }

    /// The app left the screen. What the phone felt meanwhile is unknown, so a walk that was under way does not count.
    public mutating func leave() {
        switch step {
        case .travel, .walk, .still: if interruption == nil { interruption = .left }
        case .place, .learning, .knocks, .briefing, .result: break
        }
    }

    // MARK: What the phone measures

    /// About ten times a second.
    public mutating func update(_ s: ContactSnapshot, _ numbers: ContactNumbers, at time: Double) {
        now = time
        if stepStart == nil { stepStart = time }
        look(s)
        guard interruption == nil, step != .result else { return }
        if s.phase == .listening { collect(s) }
        let isResting: Bool = switch s.phase { case .listening, .calibrating: true; default: false }
        if isResting, step == .learning || step == .still, numbers.rms > 0 { quietEnergy += numbers.rms * numbers.rms; quietCount += 1 }
        switch step {
        case .place:
            guard readiness.isStill, readiness.hasVibration, flatIsFine || !readiness.isLyingFlat,
                  readiness.hasMicrophone != nil || elapsed > 4, elapsed > 3.5 else { return }
            go(.learning)
        case .learning:
            switch s.phase {
            case .calibrating(let p): progress = min(0.95, p)
            case .listening where elapsed >= 3: progress = 1; isLearningAgain = false; go(hasKnocked ? .briefing : .knocks)
            case .listening: progress = max(progress, min(0.95, elapsed / 3))
            default: progress = 0
            }
        case .knocks:
            if !isResting || isCalibrating(s) { isLearningAgain = true; go(.learning); return }
            isWaitingLong = elapsed > Self.patience
            // A rhythm may be found in three knocks, but its beats are not knocks.
            let n = count(from: stepStart ?? time, to: .infinity, withFaint: false)
            knocked = (min(n.felt, Self.knocksAsked), min(n.heard, Self.knocksAsked))
            if max(knocked.felt, knocked.heard) < Self.knocksAsked { knocksDone = nil }
            // A moment to see the third one appear, and for the other sense to report it too.
            else if let done = knocksDone { if time - done > 1.5 { finishKnocks() } }
            else { knocksDone = time }
        case .briefing, .result: break
        case .travel:
            // The last touch may have shaken the phone: the walk begins when it listens again.
            if elapsed >= travel, s.phase == .listening { walkStart = time; go(.walk) }
            else if elapsed > travel + 30 { interruption = isResting ? .noData : .moved }
        case .walk:
            peak = max(peak, numbers.peak)
            if watch(s) { return }
            if elapsed >= Self.walkSeconds { go(.still) }
        case .still:
            let start = stepStart ?? time
            if s.phase == .handled || isCalibrating(s) {
                // Somebody came back early. What was measured before that counts, if it is enough.
                let end = time - 1.5
                guard end - start - Self.settling >= Self.shortestStill else { interruption = .moved; return }
                stillEnd = end; go(.result)
            } else if watch(s) { return }
            else if elapsed >= Self.stillSeconds + Self.lateness { stillEnd = start + Self.stillSeconds; go(.result) }
        }
    }

    /// True when the walk is lost.
    private mutating func watch(_ s: ContactSnapshot) -> Bool {
        if s.phase == .handled || isCalibrating(s) { interruption = .moved; return true }
        guard s.phase != .listening else { silentSince = nil; return false }
        silentSince = silentSince ?? now
        if now - (silentSince ?? now) > 2 { interruption = .noData }
        return interruption != nil
    }
    private func isCalibrating(_ s: ContactSnapshot) -> Bool { if case .calibrating = s.phase { true } else { false } }

    private mutating func look(_ s: ContactSnapshot) {
        let rests: Bool = switch s.phase { case .listening, .calibrating: true; default: false }
        stillSince = rests ? stillSince ?? now : nil
        readiness.isStill = stillSince.map { now - $0 >= 1 } ?? false
        readiness.hasVibration = s.phase != .noData && s.phase != .tooSlow
        readiness.hasMicrophone = s.microphoneLive ? true : elapsed > 4 ? false : readiness.hasMicrophone
        readiness.isLyingFlat = s.isLyingFlat
    }

    private mutating func collect(_ s: ContactSnapshot) {
        for i in s.impulses {
            let felt = i.source != .sound, heard = i.source != .vibration
            if let k = beats.firstIndex(where: { !$0.isFaint && abs($0.time - i.time) < 0.02 }) {
                // The second sense may report the same knock a moment later.
                if felt { beats[k].isFelt = true }
                if heard { beats[k].isHeard = true }
            } else { beats.append(Beat(time: i.time, isFelt: felt, isHeard: heard)) }
        }
        // The faint rhythm is drawn anew each time, so what it said before about the same stretch is replaced.
        if let first = s.faintBeats.first {
            beats.removeAll { $0.isFaint && $0.time > first - 0.1 }
            beats += s.faintBeats.map { Beat(time: $0, isFelt: true, isHeard: false, isFaint: true) }
        }
        let clear = beats.filter { !$0.isFaint }.map(\.time)
        beats.removeAll { b in b.isFaint && clear.contains { abs($0 - b.time) < 0.1 } }
        beats.sort { $0.time < $1.time }
        if step.rawValue < Step.knocks.rawValue { beats.removeAll() }
    }

    private mutating func finishKnocks() { hasKnocked = true; isWaitingLong = false; go(.briefing) }
    private mutating func go(_ next: Step) {
        // Also the clock of what is being counted: a knock belongs to the step in which it happened.
        step = next; stepStart = now; knocksDone = nil; isWaitingLong = false
        if next == .learning { progress = 0; quietEnergy = 0; quietCount = 0 }
    }
    private func count(from: Double, to: Double, withFaint: Bool = true) -> (felt: Int, heard: Int) {
        let some = beats.filter { $0.time >= from && $0.time < to && (withFaint || !$0.isFaint) }
        return (some.filter(\.isFelt).count, some.filter(\.isHeard).count)
    }

    // MARK: For the screen

    private var elapsed: Double { now - (stepStart ?? now) }
    public var tapsFelt: Int { knocked.felt }
    public var tapsHeard: Int { knocked.heard }
    private var length: Double? {
        switch step { case .travel: travel; case .walk: Self.walkSeconds; case .still: Self.stillSeconds; default: nil }
    }
    /// Whole seconds left of a timed step; 0 while it waits for the phone to listen.
    public var secondsLeft: Int? { length.map { max(0, Int(($0 - elapsed).rounded(.up))) } }
    public var share: Double { length.map { min(1, elapsed / $0) } ?? 0 }
    /// Steps felt or heard since the walk began.
    public var walked: (felt: Int, heard: Int) {
        step.rawValue < Step.walk.rawValue ? (0, 0) : count(from: walkStart, to: walkStart + Self.walkSeconds)
    }

    /// The course to look at on return. Seconds since the walk began.
    public struct Timeline: Sendable, Equatable {
        public var beats: [Beat]
        public var length: Double
        public var walkEnd: Double
        /// From here on nobody should have moved.
        public var stillStart: Double
    }
    public var timeline: Timeline? {
        guard step.rawValue >= Step.walk.rawValue else { return nil }
        let end = (stillEnd ?? walkStart + Self.walkSeconds + Self.stillSeconds) - walkStart
        return Timeline(beats: beats.filter { $0.time >= walkStart && $0.time < walkStart + end }.map { b in var b = b; b.time -= walkStart; return b },
                        length: end, walkEnd: Self.walkSeconds, stillStart: Self.walkSeconds + Self.settling)
    }

    /// nil before the end.
    public func check(place: String, at date: Date = .now) -> WallCheck? {
        guard step == .result, let stillEnd else { return nil }
        let from = walkStart + Self.walkSeconds + Self.settling
        let walk = count(from: walkStart, to: walkStart + Self.walkSeconds), stray = count(from: from, to: stillEnd)
        return WallCheck(id: id, date: date, place: place, tapsAsked: Self.knocksAsked, tapsFelt: knocked.felt, tapsHeard: knocked.heard,
                         stepsFelt: walk.felt, stepsHeard: walk.heard, falseFelt: stray.felt, falseHeard: stray.heard,
                         noise: quietCount > 0 ? (quietEnergy / Double(quietCount)).squareRoot() : 0, peak: peak,
                         walkSeconds: Self.walkSeconds, stillSeconds: stillEnd - from, simulated: isDemo)
    }
}

/// The one thing worth trying next after a check. nil when the wall let steps through.
public enum WallCheckAdvice: Sendable, Equatable {
    case removeSource, turnOnMicrophone, touchTheWall, floor, otherSpot, secondPhone

    /// - Parameter failedBefore: earlier checks without a good result, at any place.
    public init?(_ c: WallCheck, isMicrophoneOn: Bool, isLyingFlat: Bool, failedBefore: Int) {
        guard !c.isPassed else { return nil }
        // Something else shakes the wall: no spot is any good until it stops.
        if c.falseFelt >= 5 { self = .removeSource }
        // Three ways to place the phone are enough to know this home.
        else if failedBefore >= 3 { self = .secondPhone }
        else if c.tapsAsked > 0, 3 * c.tapsFelt < 2 * c.tapsAsked { self = isLyingFlat ? .otherSpot : .touchTheWall }
        else if !isMicrophoneOn { self = .turnOnMicrophone }
        else { self = isLyingFlat || failedBefore % 2 == 1 ? .otherSpot : .floor }
    }

    public var title: String {
        switch self {
        case .removeSource: L("Titreşimin kaynağını kapat", "Turn off what shakes the wall")
        case .turnOnMicrophone: L("Mikrofonu aç", "Turn on the microphone")
        case .touchTheWall: L("Telefonu duvara daha sıkı daya", "Press the phone closer to the wall")
        case .floor: L("Telefonu zemine yatır", "Lay the phone on the floor")
        case .otherSpot: L("Başka bir nokta dene", "Try another spot")
        case .secondPhone: L("İkinci bir telefon kullan", "Use a second phone")
        }
    }
    public var text: String {
        switch self {
        case .removeSource: L("Kimse yürümezken de duvar titredi. Çamaşır makinesi, fan ya da müzik varsa kapat, sonra yeniden dene.",
                              "The wall shook while nobody walked. Turn off a washing machine, fan or music, then try again.")
        case .turnOnMicrophone: L("Mikrofon kapalıydı. Hafif adımları çoğu zaman önce o duyar. İzni aç, sonra yeniden dene.",
                                  "The microphone was off. It is often the first to notice light steps. Allow it, then try again.")
        case .touchTheWall: L("Vuruşlar bile hissedilmedi. Kılıfı çıkar, telefonun arkası duvara tam değsin. Biraz oyun hamuru ya da çift taraflı bant kaymasını önler.",
                              "Not even the knocks were felt. Take off the case and let the back of the phone touch the wall. Some putty or double-sided tape keeps it from slipping.")
        case .floor: L("Duvarın dibine, halısız yere sırtüstü yatır. Adımlar zeminden çoğu zaman daha iyi yayılır.",
                       "On its back, beside the wall, not on a carpet. Steps often travel better through the floor.")
        case .otherSpot: L("Bir iki metre yana geç. Kapı kenarı ve ince bölme duvar, dış duvardan daha iyi iletir.",
                           "Move a metre or two along. Door frames and thin partition walls carry more than outside walls.")
        case .secondPhone: L("Birkaç denemede de adımlar ulaşmadı. Bu duvar titreşimi iletmiyor olabilir. Odaya konan ikinci bir telefon kamerayla görür.",
                             "Steps did not get through in several tries. This wall may not carry vibration. A second phone in that room sees with its camera.")
        }
    }
}
