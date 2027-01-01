#if os(iOS)
import AVFAudio
import Foundation
import os
import SoundAnalysis
import ContactCore
import RadarKit

enum MicrophoneState: Equatable, Sendable {
    case starting, live, denied
    /// A call, another app, sonar or the siren, or no usable input. Retried by itself.
    case interrupted
}

/// Owns the accelerometer, the microphone and the sound classifier for one start/stop cycle.
/// Queues: `work` runs the pipeline, `audio` builds and tears down the microphone, `classify` runs SoundAnalysis.
/// Audio buffers live only until both have read them. Nothing is written, played back or sent.
final class ContactHardware: @unchecked Sendable {
    struct Handlers: Sendable {
        /// Ten times a second, with the numbers since the last one and the clock of the measurement.
        var tick: @Sendable (ContactSnapshot, ContactNumbers, _ now: Double) -> Void
        var microphone: @Sendable (MicrophoneState) -> Void
        var sounds: @Sendable ([HouseholdSound]) -> Void
        /// False while sounds arrive but iOS cannot tell what they are.
        var recognises: @Sendable (Bool) -> Void
    }

    private let work = DispatchQueue(label: "contact.work", qos: .userInitiated)
    /// One for all runs: the next one opens the microphone only after the last one has closed it.
    private static let audio = DispatchQueue(label: "contact.audio", qos: .userInitiated)
    private var audio: DispatchQueue { Self.audio }
    private let handlers: Handlers
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    // work queue
    private let pipeline = ContactPipeline()
    private var demo: DemoFeed?
    private var timer: DispatchSourceTimer?
    private var motion: MotionSubscription?

    // audio queue
    private var engine: AVAudioEngine?
    private var microphone: MicrophoneState?
    private var microphoneStarted = 0.0
    private var classifier: HouseholdClassifier?
    private var observers: [NSObjectProtocol] = []
    private let lastBuffer = OSAllocatedUnfairLock(initialState: 0.0)
    /// Last one that was not all zeros. A muted microphone delivers exact zeros; a real one never does.
    private let lastSound = OSAllocatedUnfairLock(initialState: 0.0)

    init(handlers: Handlers) { self.handlers = handlers }

    func start(demo isDemo: Bool) {
        if isDemo {
            work.sync { demo = DemoFeed(pipeline: pipeline) }
        } else {
            startMotion()
            observeAudio()
            requestMicrophone()
        }
        let timer = DispatchSource.makeTimerSource(queue: work)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    /// Closing the microphone can take a tenth of a second, so it happens behind the caller's back. `AudioDesk` keeps the order.
    func stop() {
        stopped.withLock { $0 = true }
        timer?.cancel()
        motion?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        audio.async { self.closeMicrophone(); AudioDesk.shared.leave(.contact) }
    }

    func setWall(_ trust: WallTrust, noise: Double?) { work.async { self.pipeline.wall = trust; self.pipeline.checkedNoise = noise } }
    /// Learns quiet again; the microphone stays open.
    func relearn() { work.async { self.pipeline.relearn() } }
    /// What the made-up people do from now on.
    func play(_ scene: DemoScene) { work.async { self.demo?.scene = scene } }
    /// After the app was away: do not wait for the next regular look at the microphone.
    func wake() {
        audio.async { [self] in
            guard !isStopped, let state = microphone else { return }
            // The user may have come back from Settings.
            if state == .denied { if AVAudioApplication.shared.recordPermission == .granted { openMicrophone() } }
            else if engine?.isRunning != true { openMicrophone() }
        }
    }

    private var isStopped: Bool { stopped.withLock { $0 } }
    private static var uptime: Double { ProcessInfo.processInfo.systemUptime }

    private func tick() {
        guard !isStopped else { return }
        if let demo {
            for sound in demo.advance() { handlers.sounds([sound]) }
            handlers.tick(pipeline.snapshot(now: demo.time), pipeline.takeNumbers(), demo.time)
            return
        }
        let now = Self.uptime
        handlers.tick(pipeline.snapshot(now: now), pipeline.takeNumbers(), now)
        audio.async { [weak self] in self?.checkMicrophone() }
    }

    // MARK: Accelerometer

    private func startMotion() {
        let queue = OperationQueue()
        queue.underlyingQueue = work
        queue.maxConcurrentOperationCount = 1
        // Starts the sensor again by itself when it falls silent.
        motion = MotionHub.shared.subscribe(rate: MotionHub.highestRate, queue: queue) { [weak self] m in
            guard let self, !self.isStopped else { return }
            self.pipeline.addMotion(time: m.time, acceleration: m.gravity + m.userAcceleration, rotation: m.rotationRate)
        }
    }

    // MARK: Microphone

    private func requestMicrophone() {
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            guard let self else { return }
            self.audio.async {
                guard !self.isStopped else { return }
                if granted { self.openMicrophone() } else { self.report(.denied) }
            }
        }
    }

    private func observeAudio() {
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ body: @escaping @Sendable (ContactHardware, Notification) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                guard let self else { return }
                nonisolated(unsafe) let note = note
                self.audio.async { if !self.isStopped { body(self, note) } }
            })
        }
        on(AVAudioSession.interruptionNotification) { me, note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard me.microphone != nil, me.microphone != .denied else { return }
            if raw == AVAudioSession.InterruptionType.began.rawValue { me.giveUp() } else { me.openMicrophone() }
        }
        // The engine stops itself when the route or the hardware format changes.
        on(.AVAudioEngineConfigurationChange) { me, note in
            guard let engine = me.engine, note.object as? AVAudioEngine === engine, !engine.isRunning else { return }
            me.openMicrophone()
        }
        on(AVAudioSession.mediaServicesWereResetNotification) { me, _ in
            guard me.microphone != nil, me.microphone != .denied else { return }
            me.openMicrophone()
        }
    }

    private func openMicrophone() {
        closeMicrophone()
        microphoneStarted = Self.uptime
        report(.starting)
        do {
            // Throws while sonar or the siren has the session; the regular look tries again.
            try AudioDesk.shared.take(.contact)
            let engine = AVAudioEngine()
            let input = engine.inputNode
            guard input.outputFormat(forBus: 0).sampleRate > 0, input.outputFormat(forBus: 0).channelCount > 0 else { giveUp(); return }
            let classifier = HouseholdClassifier(found: handlers.sounds, works: handlers.recognises)
            self.classifier = classifier
            // nil format: always the node's own, so a route change cannot cause a mismatch.
            input.installTap(onBus: 0, bufferSize: 4800, format: nil) { [weak self] buffer, when in
                self?.received(buffer, when, classifier)
            }
            engine.prepare()
            self.engine = engine
            try engine.start()
        } catch is AudioDesk.Busy {
            // Sonar may be just about to leave. An earlier claim is kept: after the siren the session then stays open, and on a
            // locked phone iOS would not let us open it again.
            closeMicrophone()
            retry(in: 1)
        } catch { giveUp() }
    }

    /// For now: `checkMicrophone` tries again. Other apps get the sound back meanwhile.
    private func giveUp() {
        closeMicrophone()
        AudioDesk.shared.leave(.contact)
        retry(in: 5)
    }
    private func retry(in wait: Double) {
        microphoneStarted = Self.uptime - 5 + wait
        report(.interrupted)
    }

    private func closeMicrophone() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        classifier?.close()
        classifier = nil
    }

    /// Tap callback, not the real-time thread. Copies and leaves.
    private func received(_ buffer: AVAudioPCMBuffer, _ when: AVAudioTime, _ classifier: HouseholdClassifier) {
        guard !isStopped, let data = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let rate = buffer.format.sampleRate, now = Self.uptime
        let length = Double(buffer.frameLength) / rate
        // Same clock as CMLogItem.timestamp: seconds since boot.
        let time = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : now - length
        let samples = Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
        lastBuffer.withLock { $0 = now }
        if samples.contains(where: { $0 != 0 }) { lastSound.withLock { $0 = now } }
        work.async { [pipeline] in
            samples.withUnsafeBufferPointer { pipeline.addSound($0, rate: rate, time: time) }
        }
        classifier.add(buffer, at: when.sampleTime)
    }

    /// Runs with every tick. Notices silent failures and retries every few seconds.
    private func checkMicrophone() {
        guard !isStopped, let state = microphone, state != .denied else { return }
        let now = Self.uptime, quiet = now - lastBuffer.withLock { $0 }
        if engine != nil, quiet < 1 {
            if now - lastSound.withLock({ $0 }) < 1 { report(.live) }
            else if now - microphoneStarted > 3 {
                report(.interrupted)
                // Seldom, because on a locked phone it might not open again, and the open microphone keeps the app running.
                if now - microphoneStarted > 60 { openMicrophone() }
            }
        }
        else if now - microphoneStarted > 5, quiet > 3 {
            report(.interrupted)
            openMicrophone()
        } else if quiet > 3, state == .live { report(.interrupted) }
    }

    private func report(_ state: MicrophoneState) {
        // While retrying, keep saying "interrupted" instead of flickering.
        if state == .starting, microphone == .interrupted { return }
        guard state != microphone else { return }
        microphone = state
        handlers.microphone(state)
    }
}

/// SoundAnalysis on the live stream. Asks each result about the allowed classes only;
/// scores for speech and everything else are never read.
private final class HouseholdClassifier: NSObject, SNResultsObserving, @unchecked Sendable {
    private let queue = DispatchQueue(label: "contact.classify", qos: .utility)
    private let found: @Sendable ([HouseholdSound]) -> Void
    private var analyzer: SNAudioStreamAnalyzer?
    private var allowed: Set<String> = []
    private var retryAt = 0.0
    private var wait = 10.0
    private var isWorking = true
    private let works: @Sendable (Bool) -> Void
    /// Buffers waiting for the classifier. If it falls behind, sound is dropped rather than queued.
    private let state = OSAllocatedUnfairLock(initialState: (waiting: 0, closed: false))

    init(found: @escaping @Sendable ([HouseholdSound]) -> Void, works: @escaping @Sendable (Bool) -> Void) { self.found = found; self.works = works }

    func add(_ buffer: AVAudioPCMBuffer, at position: AVAudioFramePosition) {
        let go = state.withLock { s in
            guard !s.closed, s.waiting < 10 else { return false }
            s.waiting += 1
            return true
        }
        guard go else { return }
        nonisolated(unsafe) let buffer = buffer
        queue.async { [self] in
            defer { state.withLock { $0.waiting -= 1 } }
            guard !state.withLock({ $0.closed }) else { return }
            if analyzer == nil, ProcessInfo.processInfo.systemUptime >= retryAt { open(buffer.format) }
            analyzer?.analyze(buffer, atAudioFramePosition: position)
        }
    }

    func close() {
        state.withLock { $0.closed = true }
        queue.async { [self] in analyzer?.removeAllRequests(); analyzer = nil }
    }

    private func open(_ format: AVAudioFormat) {
        do {
            let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
            // Long enough for a bark or a meow, short enough to show it while it matters.
            request.windowDuration = CMTime(seconds: 1.5, preferredTimescale: 16_000)
            request.overlapFactor = 0.5
            allowed = Set(request.knownClassifications).intersection(HouseholdSound.allCases.map(\.rawValue))
            let analyzer = SNAudioStreamAnalyzer(format: format)
            try analyzer.add(request, withObserver: self)
            self.analyzer = analyzer
        } catch { broke() }
    }

    /// queue. Tries again after 10 s, then ever more seldom, at least every five minutes.
    private func broke() {
        analyzer = nil
        retryAt = ProcessInfo.processInfo.systemUptime + wait
        wait = min(300, wait * 2)
        if isWorking { isWorking = false; works(false) }
    }

    func request(_ request: any SNRequest, didFailWithError error: any Error) {
        queue.async { [self] in if !state.withLock({ $0.closed }), analyzer != nil { broke() } }
    }

    func request(_ request: any SNRequest, didProduce result: any SNResult) {
        guard let result = result as? SNClassificationResult, !state.withLock({ $0.closed }) else { return }
        queue.async { [self] in if !isWorking { isWorking = true; wait = 10; works(true) } }
        let sounds = HouseholdSound.recognised { sound in
            allowed.contains(sound.rawValue) ? result.classification(forIdentifier: sound.rawValue)?.confidence : nil
        }
        if !sounds.isEmpty { found(sounds) }
    }
}

/// What happens behind the demo wall.
enum DemoScene: Sendable { case story, silence, knocks, walk }

/// Demo mode: made-up samples through the real pipeline.
private final class DemoFeed {
    private let pipeline: ContactPipeline
    private var wall = SyntheticWall(seed: 7)
    private(set) var time = 0.0
    private var soundTime = 0.0
    private var walks = 0
    private var nextWalk = 9.0
    private var nextSound = 14.0

    var scene = DemoScene.story {
        didSet {
            guard scene != oldValue else { return }
            wall.thumps.removeAll { $0.time > time }
            nextWalk = time + 9; nextSound = time + 14
            switch scene {
            case .knocks: for i in 0..<3 { wall.thumps.append(.init(time: time + 2 + 1.1 * Double(i), vibration: 0.03, sound: 0.06)) }
            case .walk: wall.steps(from: time + 0.6, count: 33, cadence: 1.8, vibration: 0.008, sound: 0.02)
            case .story, .silence: break
            }
        }
    }

    init(pipeline: ContactPipeline) {
        self.pipeline = pipeline
        time = ProcessInfo.processInfo.systemUptime
        soundTime = time
        nextWalk += time; nextSound += time
    }

    func advance() -> [HouseholdSound] {
        let end = ProcessInfo.processInfo.systemUptime
        if end - time > 1 { time = end - 0.1; soundTime = time }
        wall.thumps.removeAll { $0.time < end - 2 }
        if scene == .story, end > nextWalk {
            let nearing = walks % 2 == 0
            wall.steps(from: end + 0.5, count: 11, cadence: nearing ? 1.9 : 1.6, vibration: nearing ? 0.006 : 0.02,
                       sound: nearing ? 0.015 : 0.04, dBPerStep: nearing ? 1.1 : -1.1)
            walks += 1; nextWalk = end + 15
        }
        while time + 0.01 <= end {
            time += 0.01
            let m = wall.motion(at: time)
            pipeline.addMotion(time: time, acceleration: m.acceleration, rotation: m.rotation)
        }
        let count = Int((time - soundTime) * SyntheticWall.soundRate)
        if count > 0 {
            wall.sound(from: soundTime, count: count).withUnsafeBufferPointer {
                pipeline.addSound($0, rate: SyntheticWall.soundRate, time: soundTime)
            }
            soundTime += Double(count) / SyntheticWall.soundRate
        }
        guard scene == .story, end > nextSound else { return [] }
        nextSound = end + 21
        return [walks % 2 == 0 ? .catMeow : .dogBark]
    }
}
#endif
