#if os(iOS)
import Combine
import SwiftUI
import UIKit
import ContactCore
import RadarKit

/// Values that change 10 times a second. Only the trace watches them.
@MainActor public final class ContactLive: ObservableObject {
    @Published public internal(set) var snapshot = ContactSnapshot.empty
}

/// The texts of the wall screen, looked at three times a second and published only when a reader would see a difference.
@MainActor public final class ContactFace: ObservableObject {
    @Published public internal(set) var readout = ContactReadout(state: .idle, snapshot: .empty)
    /// 0...1 in steps of a twentieth while quiet is being learned.
    @Published public internal(set) var progress: Double?
    @Published public internal(set) var isLyingFlat = false

    func show(_ state: SensorState, _ s: ContactSnapshot) {
        let new = ContactReadout(state: state, snapshot: s)
        if new != readout { readout = new }
        let p: Double? = if case .calibrating(let p) = state { (p * 20).rounded() / 20 } else { nil }
        if p != progress { progress = p }
        if s.isLyingFlat != isLyingFlat { isLyingFlat = s.isLyingFlat }
    }
}

/// A sound that was recognised, once for each time it was made.
public struct RecognisedSound: Sendable, Equatable {
    public var sound: HouseholdSound
    public var date: Date
    public var simulated: Bool
}

/// Phone resting against the wall: accelerometer plus the low band of the microphone.
@MainActor public final class ContactEngine: SensorEngine {
    public let kind: SensorKind = .contact
    @Published public private(set) var state: SensorState = .idle
    @Published public private(set) var isWanted = false
    @Published public private(set) var sounds = HouseholdSoundLog()
    /// Set when the microphone does not help. The accelerometer goes on alone.
    public var microphoneNote: String? { microphone == .denied || microphone == .interrupted ? microphoneProblem.text : nil }
    public var isMicrophoneDenied: Bool { microphone == .denied }
    /// False while the microphone hears but iOS cannot tell what it is. The wall is measured all the same. Tried again by itself.
    @Published public private(set) var recognisesSounds = true
    /// Sound is really arriving. Unlike the snapshot for the screen, also up to date in the background.
    public private(set) var isMicrophoneLive = false
    /// True while the accelerometer shows the phone being moved or picked up. Always a real measurement: false in demo
    /// mode, without data and when stopped.
    @Published public private(set) var isHandled = false
    /// Made-up signals through the real pipeline, for showing the screen without a wall. Every reading is marked simulated.
    @Published public var isDemo = false {
        didSet {
            guard isDemo != oldValue else { return }
            // Also when nothing runs: a made-up bark must not stand in the real list later.
            sounds.isDemo = isDemo
            if isWanted { stop(); start() }
            applyWall()
        }
    }
    public let live = ContactLive()
    public let face = ContactFace()
    /// Called at the start of every real run, before the microphone is opened: let go of it elsewhere here.
    public var onWillStart: (() -> Void)?

    // MARK: The wall

    /// Results of the wall check. Without one, no wall is known to let steps through and quiet never counts as calm.
    public var checks: WallCheckStore? {
        didSet {
            guard checks !== oldValue else { return }
            // Published before the value is set, so it is read one turn later.
            following = checks?.$checks.receive(on: DispatchQueue.main).sink { [weak self] _ in MainActor.assumeIsolated { self?.applyWall() } }
            applyWall()
        }
    }
    /// The user's name for the spot where the phone stands now. nil = wherever the last check was made; empty = a new spot.
    @Published public var place: String? {
        didSet {
            guard place != oldValue else { return }
            UserDefaults.standard.set(place, forKey: Self.placeKey)
            applyWall()
        }
    }
    private static let placeKey = "contactPlace"
    /// What is known about this spot.
    @Published public private(set) var check: WallCheck?
    private var following: AnyCancellable?

    private let subject = PassthroughSubject<Evidence, Never>()
    public var evidence: AnyPublisher<Evidence, Never> { subject.eraseToAnyPublisher() }
    /// Every recognised sound once, however long it goes on.
    public let heard = PassthroughSubject<RecognisedSound, Never>()
    /// Measured numbers for the test data, ten times a second.
    public let trialRows = PassthroughSubject<TrialRow, Never>()
    /// Nobody records most of the time.
    public var sendsTrialRows = true
    /// For the wall check.
    let ticks = PassthroughSubject<(snapshot: ContactSnapshot, numbers: ContactNumbers, now: Double), Never>()

    @Published private var microphone: MicrophoneState?
    private var hardware: ContactHardware?
    private var current: UUID?
    private var tickCount = 0
    /// Ticks in a row without data. The phone may have slept, so one of them says nothing.
    private var silentTicks = 0
    private var lastImpulse = -Double.infinity
    private var inBackground = false
    private var lifecycle: Set<AnyCancellable> = []

    public init() {
        place = UserDefaults.standard.string(forKey: Self.placeKey)
        let center = NotificationCenter.default
        center.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.enteredBackground() } }.store(in: &lifecycle)
        center.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.leftBackground() } }.store(in: &lifecycle)
    }

    /// What does not work now is tried again until `stop()`.
    public func start() {
        guard !isWanted else { return }
        if !isDemo { onWillStart?() }
        isWanted = true
        open()
    }

    public func stop() {
        isWanted = false
        close()
        set(.idle)
    }

    /// Learns the quiet level again without closing the microphone.
    public func relearn() { hardware?.relearn() }

    func play(_ scene: DemoScene) { if isDemo { hardware?.play(scene) } }

    private func open() {
        set(.calibrating(0))
        tickCount = 0; silentTicks = 0; lastImpulse = -.infinity
        let token = UUID()
        current = token
        // Late callbacks of a stopped run carry an old token and are ignored.
        let deliver: @Sendable (@escaping @MainActor @Sendable (ContactEngine) -> Void) -> Void = { [weak self] body in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { if let self, self.current == token { body(self) } }
            }
        }
        let hardware = ContactHardware(handlers: .init(
            tick: { s, n, now in deliver { $0.received(s, n, now) } },
            microphone: { m in deliver { $0.microphone = m } },
            sounds: { list in deliver { $0.received(list) } },
            recognises: { works in deliver { if $0.recognisesSounds != works { $0.recognisesSounds = works } } }))
        self.hardware = hardware
        hardware.start(demo: isDemo)
        applyWall()
    }

    private func close() {
        current = nil
        hardware?.stop()
        hardware = nil
        live.snapshot = .empty
        isMicrophoneLive = false
        if isHandled { isHandled = false }
        if microphone != nil { microphone = nil }
        if !recognisesSounds { recognisesSounds = true }
    }

    private func applyWall() {
        let new = isDemo ? nil : place.map { checks?.forPlace($0) } ?? checks?.latest
        if new != check { check = new }
        // The demo wall is one that works.
        hardware?.setWall(isDemo ? .proven : WallTrust(new), noise: new?.noise)
    }

    /// The shell stops what may not go on. What is still wanted then, for guard mode, runs on as long as the microphone keeps
    /// the app awake; only nothing is drawn.
    private func enteredBackground() {
        inBackground = true
        guard isDemo, isWanted else { return }
        close()
        set(.paused(Phrase("Uygulama arka planda. Demo durdu.", "The app is in the background. The demo has stopped.")))
    }

    private func leftBackground() {
        inBackground = false
        guard isWanted else { return }
        if let hardware { hardware.wake() } else { open() }
    }

    private var microphoneProblem: Phrase {
        // Then not even the vibration is measured.
        if case .unavailable = state {
            return microphone == .denied ? Phrase("Mikrofon izni de kapalı.", "Microphone access is off too.")
                : Phrase("Mikrofon da şu an kullanılamıyor.", "The microphone cannot be used right now either.")
        }
        return microphoneProblemAlone
    }
    private var microphoneProblemAlone: Phrase {
        microphone == .denied ? Phrase("Mikrofon izni kapalı. Yalnız titreşim ölçülüyor.", "Microphone access is off. Only vibration is measured.")
            : Phrase("Mikrofon şu an kullanılamıyor. Yalnız titreşim ölçülüyor.", "The microphone cannot be used right now. Only vibration is measured.")
    }

    private func set(_ new: SensorState) {
        if new != state { state = new }
        face.show(state, live.snapshot)
    }

    private func received(_ list: [HouseholdSound]) {
        // A hand on the phone sounds like knocking.
        guard !isHandled else { return }
        let now = Date()
        for sound in list where sounds.add(sound, at: now, simulated: isDemo) {
            heard.send(RecognisedSound(sound: sound, date: now, simulated: isDemo))
        }
    }

    private func state(for s: ContactSnapshot) -> SensorState {
        switch s.phase {
        case .noData:
            if !isDemo, let problem = MotionHub.shared.problem { return .unavailable(problem) }
            if silentTicks < 20 { return state == .idle ? .calibrating(0) : state }
            return .paused(Phrase("Hareket sensöründen veri gelmiyor. Yeniden deneniyor.", "No data from the motion sensor. Trying again."))
        case .tooSlow: return .paused(Phrase("Hareket sensörü çok seyrek veri veriyor. Yeniden deneniyor.", "The motion sensor sends too little data. Trying again."))
        case .handled: return .paused(Phrase("Telefon hareket ediyor. Duvara yasla ve bırak.", "The phone is moving. Lean it on the wall and let go."))
        case .calibrating(let p): return .calibrating((p * 20).rounded() / 20)
        case .listening: return .running
        }
    }

    private func received(_ s: ContactSnapshot, _ n: ContactNumbers, _ now: Double) {
        tickCount += 1
        silentTicks = s.phase == .noData ? silentTicks + 1 : 0
        if !inBackground { live.snapshot = s }
        isMicrophoneLive = s.microphoneLive && !isDemo
        let handled = s.phase == .handled && !isDemo
        if handled != isHandled { isHandled = handled }
        let next = state(for: s)
        if next != state { state = next }
        if !inBackground, tickCount % 3 == 0 || next != .running { face.show(state, s) }
        ticks.send((s, n, now))

        // Time of the measurement itself, not of its arrival here.
        let time = Date().timeIntervalSinceReferenceDate - max(0, ProcessInfo.processInfo.systemUptime - s.time)
        let isListening = s.phase == .listening
        let new = s.impulses.filter { $0.time > lastImpulse }
        lastImpulse = s.impulses.last?.time ?? lastImpulse
        if n.rate > 0, sendsTrialRows {
            trialRows.send(TrialRow(time: time, kind: .contact, motion: isListening ? s.motion : nil, confidence: isListening ? s.confidence : nil,
                                    vibrationPeak: n.peak, vibrationRMS: n.rms, bands: n.spectrum.isEmpty ? nil : n.spectrum, soundLevel: n.soundLevel,
                                    felt: isListening ? new.contains { $0.source != .sound } : nil,
                                    heard: isListening && s.microphoneLive ? new.contains { $0.source != .vibration } : nil,
                                    rate: n.rate, handled: s.phase == .handled, simulated: isDemo))
        }
        guard isListening, tickCount % 2 == 0 else { return }
        subject.send(s.evidence(at: time, sound: sounds.latest(within: 5, of: Date()), simulated: isDemo))
    }
}
#endif
