#if os(iOS)
import AVFAudio
import Combine
import RadarKit
import SonarCore
import UIKit

/// Loudness of the chirp before the phone's own volume setting. It fades in over 1.5 s.
public enum SonarLevel: Float, CaseIterable, Sendable, Identifiable {
    case low = 0.08, medium = 0.2, high = 0.5
    public var id: Float { rawValue }
    public var title: String { switch self { case .low: L("Düşük", "Low"); case .medium: L("Orta", "Medium"); case .high: L("Yüksek", "High") } }
}

/// What changes while measuring, apart from the engine so that neither the shell nor the texts redraw with it. A view is
/// redrawn only for the parts it reads.
@MainActor @Observable public final class SonarLive {
    /// Nil when there is no reading or it is too old to show. At most four times a second, only when it differs.
    public internal(set) var face: SonarFace?
    /// For the graph alone, with every reading.
    var columns: [WaterfallColumn] = []
    var target: Double?
}

/// Active sonar. `start()` makes a sound that cats and dogs hear: call it only from a button the user pressed.
/// After any interruption it stays silent until `start()` is called again.
@MainActor public final class SonarEngine: SensorEngine {
    public let kind: SensorKind = .sonar
    @Published public private(set) var state: SensorState = .idle
    /// True while the chirp is playing or about to (or, in demo mode, while the simulation runs).
    @Published public private(set) var isActive = false
    /// The same: an interruption ends the run for good, because only the user may make this sound start again.
    public var isWanted: Bool { isActive }
    @Published public private(set) var level: SonarLevel = .medium
    /// False when the phone cannot tell whether it is being moved: no sensor, no permission, or no samples.
    @Published public private(set) var knowsStillness = true
    @Published public private(set) var isMotionDenied = false
    @Published public private(set) var isMicrophoneDenied = false
    /// The phone's own volume is so low that sonar hears little more than what is right beside it.
    @Published public private(set) var isVolumeLow = false
    /// The wall sensor had the microphone when sonar took it.
    @Published public private(set) var wallGaveWay = false
    public let live = SonarLive()
    /// Demo mode runs the real processing on a simulated room, plays nothing and records nothing.
    public let isDemo: Bool
    /// Called in every real run right before the microphone is opened, when nothing but the hardware can still fail: let go of it here.
    public var onWillStart: (() -> Void)?
    /// Called once after every `onWillStart`, when the speaker is silent and the microphone free again: give it back here.
    public var onDidStop: (() -> Void)?

    private let subject = PassthroughSubject<Evidence, Never>()
    public var evidence: AnyPublisher<Evidence, Never> { subject.eraseToAnyPublisher() }

    private var audio: SonarAudio?
    /// Still fading out.
    private var ending: SonarAudio?
    private var tookMicrophone = false
    private let motion = PhoneMotion()
    private var run = 0
    private var turn = 0
    private var lastArrival = Date.distantPast
    private var tasks: [Task<Void, Never>] = []
    private var observers: Set<AnyCancellable> = []

    public init(demo: Bool = false) { isDemo = demo }

    public func start() {
        guard !isActive else { return }
        guard isDemo || SonarAudio.isSupported else { return set(.unavailable(SonarAudio.unsupported)) }
        run += 1
        let id = run
        isActive = true
        live.face = nil; live.columns = []; live.target = nil
        set(.calibrating(0))
        lastArrival = Date()
        if isDemo { startDemo(id) } else { tasks.append(Task { await self.startHardware(id) }) }
        tasks.append(Task { await self.watch(id) })
    }

    /// When this returns the microphone is free for somebody else. Waits for that up to about a tenth of a second.
    public func stop() {
        end(.idle)
        ending?.waitUntilStopped()
    }

    /// The same without waiting, for a button: the fade-out must not hold up the screen.
    public func fadeOut() { end(.idle) }

    public func setLevel(_ new: SonarLevel) {
        level = new
        audio?.setLevel(new.rawValue)
    }

    /// Learn the quiet room again.
    public func recalibrate() {
        audio?.recalibrate()
        if isDemo, isActive { stop(); start() }
    }

    /// The permission may have been changed in Settings meanwhile.
    public func checkPermission() {
        guard !isDemo else { return }
        let denied = AVAudioApplication.shared.recordPermission == .denied
        if !denied, isMicrophoneDenied, !isActive { set(.idle) }
        if denied != isMicrophoneDenied { isMicrophoneDenied = denied }
    }

    // MARK: running

    private func startHardware(_ id: Int) async {
        guard await AVAudioApplication.requestRecordPermission() else {
            guard id == run else { return }
            isMicrophoneDenied = true
            return end(.unavailable(Phrase("Mikrofon izni kapalı. Ayarlar’dan Duvar için aç.", "Microphone access is off. Turn it on for Duvar in Settings.")))
        }
        guard id == run, isActive else { return }
        if isMicrophoneDenied { isMicrophoneDenied = false }
        // The permission sheet may have been answered after the app was left.
        guard UIApplication.shared.applicationState != .background else { return end(.idle) }
        let audio = SonarAudio(
            onReadings: { [weak self] readings in Task { @MainActor in self?.receive(readings, id) } },
            onFailure: { [weak self] reason in Task { @MainActor in self?.fail(reason, id) } })
        self.audio = audio
        // A wall that already gave way in the last run has not come back yet.
        wallGaveWay = AudioDesk.shared.current == .contact || (tookMicrophone && wallGaveWay)
        tookMicrophone = true
        onWillStart?()
        motion.start { [weak audio] in audio?.setPhoneMoving($0) }
        checkStillness()
        observe()
        let before = ending
        do {
            await before?.stopped()
            try await audio.start(level: level.rawValue)
        } catch {
            fail((error as? SonarAudio.Failure)?.reason ?? Phrase("Ses açılamadı. Yeniden dene.", "Could not open the audio. Try again."), id)
        }
        lastArrival = Date()
    }

    private func checkStillness() {
        let known = motion.isReporting
        if known != knowsStillness {
            knowsStillness = known
            // The last word may have been "moving", which nobody can confirm or take back now.
            if !known { audio?.setPhoneMoving(false) }
        }
        if PhoneMotion.isDenied != isMotionDenied { isMotionDenied.toggle() }
    }

    private func fail(_ reason: Phrase, _ id: Int) {
        guard id == run else { return }
        end(.unavailable(reason))
    }

    private func end(_ final: SensorState) {
        run += 1
        tasks.forEach { $0.cancel() }; tasks = []
        observers = []
        motion.stop()
        if let audio {
            self.audio = nil
            ending = audio
            audio.stop { [weak self, weak audio] in
                guard let self, self.ending === audio else { return }
                self.ending = nil
                // A new run has taken over; its own end will report.
                guard self.audio == nil, self.tookMicrophone else { return }
                self.tookMicrophone = false; self.wallGaveWay = false
                self.onDidStop?()
            }
        }
        if isActive { isActive = false }
        if isVolumeLow { isVolumeLow = false }
        // The loudest step is chosen anew each time.
        if level == .high { level = .medium }
        live.face = nil; live.target = nil
        set(final)
    }

    private func set(_ s: SensorState) { if s != state { state = s } }

    private func observe() {
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ body: @escaping (Notification) -> Void) {
            center.publisher(for: name).receive(on: DispatchQueue.main).sink(receiveValue: body).store(in: &observers)
        }
        on(AVAudioSession.interruptionNotification) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            self?.end(.paused(Phrase("Arama ya da başka bir ses araya girdi. Yeniden başlat.", "A call or another sound interrupted it. Start again.")))
        }
        on(AVAudioSession.routeChangeNotification) { [weak self] _ in
            // While the audio is still being opened, the route may pass through others.
            guard let self, isActive, live.face != nil || state == .running, let problem = SonarAudio.routeProblem() else { return }
            end(.unavailable(problem))
        }
        on(AVAudioSession.mediaServicesWereResetNotification) { [weak self] _ in
            self?.end(.paused(Phrase("Telefonun ses sistemi yenilendi. Yeniden başlat.", "The phone’s audio system was reset. Start again.")))
        }
        on(UIApplication.didEnterBackgroundNotification) { [weak self] _ in
            self?.end(.paused(Phrase("Uygulamadan çıkınca durdu. Yeniden başlat.", "Stopped when you left the app. Start again.")))
        }
    }

    /// Says so when the microphone goes quiet instead of leaving an old number on screen.
    private func watch(_ id: Int) async {
        while id == run {
            try? await Task.sleep(for: .milliseconds(500))
            guard id == run, !Task.isCancelled else { return }
            if let audio {
                checkStillness()
                let low = await audio.volume() < 0.35
                guard id == run else { return }
                if low != isVolumeLow { isVolumeLow = low }
            }
            if audio != nil || isDemo, Date().timeIntervalSince(lastArrival) > 1.5 {
                live.face = nil; live.target = nil
                set(.paused(Phrase("Mikrofondan veri gelmiyor. Durdurup yeniden başlat.", "No data from the microphone. Stop and start again.")))
            }
        }
    }

    private func receive(_ readings: [SonarReading], _ id: Int) {
        // A buffer holds one reading, rarely two. Keep every column, publish the newest.
        guard id == run, let last = readings.last else { return }
        lastArrival = Date()
        live.columns = (live.columns + readings.map(WaterfallColumn.init)).suffix(WaterfallColumn.kept)
        if live.target != last.target?.range { live.target = last.target?.range }
        switch last.status {
        case .measuring: set(.running)
        case .calibrating(let p): set(.calibrating((p * 50).rounded() / 50))
        case .seekingDirectPath: set(.calibrating(0))
        default: set(.paused(Phrase { SonarText.pauseReason(last.status) ?? "" }))
        }
        turn += 1
        guard last.status == .measuring else {
            if live.face != nil { live.face = nil }
            return
        }
        let face = SonarFace(last)
        // Every second one is enough to read, but coming and going is shown at once.
        if face != live.face, turn % 2 == 0 || (face.target == nil) != (live.face?.target == nil) { live.face = face }
        subject.send(last.evidence(at: Date().timeIntervalSinceReferenceDate, knowsStillness: isDemo || knowsStillness, simulated: isDemo))
    }

    // MARK: demo

    private func startDemo(_ id: Int) {
        tasks.append(Task.detached(priority: .userInitiated) { [weak self] in
            guard let room = DemoRoom() else { return }
            let clock = ContinuousClock()
            var next = clock.now
            while !Task.isCancelled {
                let readings = room.step()
                if !readings.isEmpty { await self?.receive(readings, id) }
                next += .milliseconds(100)
                try? await clock.sleep(until: next)
            }
        })
    }
}

/// Used by one task only. A quiet room and an ordinary person, so that the demo promises no more than the estimate allows.
private final class DemoRoom: @unchecked Sendable {
    private let simulator: RoomSimulator, processor: SonarProcessor
    init?() {
        guard let spec = ChirpSpec(sampleRate: 48_000), let processor = try? SonarProcessor(spec: spec) else { return nil }
        self.processor = processor
        simulator = RoomSimulator(spec: spec)
        simulator.noise = 0.0001
        simulator.movers = [.init(strength: SonarProcessor.personEcho) { t in
            // Comes in, stands moving in place, leaves, and the room stays empty for a while.
            let u = (t - 8).truncatingRemainder(dividingBy: 24)
            guard t > 8, u < 17 else { return nil }
            if u < 5 { return 3.7 - 0.5 * u }
            if u < 11 { return 1.2 + 0.03 * sin(5 * u) }
            return 1.2 + 0.45 * (u - 11)
        }]
    }
    func step() -> [SonarReading] {
        let at = simulator.position
        return processor.process(simulator.render(4800), sampleTime: at)
    }
}
#endif
