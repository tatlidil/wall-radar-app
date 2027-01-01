#if os(iOS)
import AVFAudio
import RadarKit
import SonarCore

/// Plays the chirp and records the room. All hardware work happens on one serial queue, all processing on another,
/// so neither the main thread nor an audio thread ever waits.
///
/// The chirp is a looping buffer in a player node rather than a render callback: Apple marks real-time render blocks
/// as unsuitable for Swift (AVAudioSourceNode.h, iOS 27 SDK), and a loop of whole periods keeps exact time anyway.
final class SonarAudio: @unchecked Sendable {
    struct Failure: Error {
        let reason: Phrase
        init(_ turkish: String, _ english: String) { reason = Phrase(turkish, english) }
        init(_ reason: Phrase) { self.reason = reason }
    }
    /// The simulator would play through the Mac's own speaker.
    #if targetEnvironment(simulator)
    static let isSupported = false
    #else
    static let isSupported = true
    #endif
    static let unsupported = Phrase("Sonar yalnızca gerçek iPhone’da çalışır.", "Sonar only works on a real iPhone.")

    private let io = DispatchQueue(label: "duvar.sonar.io", qos: .userInitiated)
    private let work = DispatchQueue(label: "duvar.sonar.dsp", qos: .userInitiated)
    // Confined to `io`.
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var observer: NSObjectProtocol?
    private var ramp: DispatchSourceTimer?
    private var restarts = 0
    /// One instance is one run. A start that was still on its way when stop() came must not make a sound.
    private var isStopped = false
    private var level: Float = 0
    private var holdsDesk = false
    // Confined to `work`.
    private var processor: SonarProcessor?
    private var moving = false
    private var session = 0

    /// Called on the processing queue.
    private let onReadings: @Sendable ([SonarReading]) -> Void
    private let onFailure: @Sendable (Phrase) -> Void

    init(onReadings: @escaping @Sendable ([SonarReading]) -> Void, onFailure: @escaping @Sendable (Phrase) -> Void) {
        self.onReadings = onReadings; self.onFailure = onFailure
    }

    // MARK: control

    func start(level: Float) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            io.async {
                guard !self.isStopped else { return done.resume(throwing: Failure("Durduruldu.", "Stopped.")) }
                self.level = level
                do { try self.open(); done.resume() } catch { self.close(); done.resume(throwing: error) }
            }
        }
    }

    /// Fades out and lets go of the session, then calls `done` on the main queue.
    func stop(_ done: @escaping @MainActor () -> Void) {
        io.async { [self] in
            isStopped = true; close()
            DispatchQueue.main.async { MainActor.assumeIsolated(done) }
        }
    }
    /// Blocks until a `stop` has done its work: then the speaker is silent and another sensor can take the microphone.
    func waitUntilStopped() { io.sync {} }
    func stopped() async { await withCheckedContinuation { done in io.async { done.resume() } } }

    /// The phone's own volume, 0...1.
    func volume() async -> Float {
        await withCheckedContinuation { done in io.async { done.resume(returning: AVAudioSession.sharedInstance().outputVolume) } }
    }

    func setLevel(_ target: Float) {
        io.async { [self] in
            self.level = target
            guard let player = self.player else { return }
            self.ramp?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.io)
            let from = player.volume
            var step: Float = 0
            timer.schedule(deadline: .now(), repeating: .milliseconds(40))
            timer.setEventHandler { [weak self] in
                step += 1
                player.volume = from + (target - from) * min(step / 15, 1)
                if step >= 15 { self?.ramp?.cancel(); self?.ramp = nil }
            }
            self.ramp = timer
            timer.resume()
        }
    }

    func setPhoneMoving(_ value: Bool) { work.async { self.moving = value; self.processor?.phoneMoving = value } }
    func recalibrate() { work.async { self.processor?.recalibrate() } }

    // MARK: io queue

    private func open() throws {
        guard Self.isSupported else { throw Failure(Self.unsupported) }
        do {
            try AudioDesk.shared.take(.sonar)
            holdsDesk = true
        } catch is AudioDesk.Busy {
            throw Failure("Alarm çalarken sonar çalışmaz.", "Sonar does not run while the alarm sounds.")
        } catch {
            throw Failure("Ses açılamadı. Mikrofonu kullanan başka uygulama varsa kapat, yeniden dene.", "Could not open the audio. Close any other app that uses the microphone and try again.")
        }
        if let problem = Self.routeProblem() { throw Failure(problem) }
        guard AVAudioSession.sharedInstance().outputVolume > 0.02 else {
            throw Failure("Telefonun sesi kapalı. Ses tuşuyla yarıya kadar aç, sonra başlat.", "The phone’s volume is at zero. Turn it up to about half, then start.")
        }

        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        if input.isVoiceProcessingEnabled { try? input.setVoiceProcessingEnabled(false) }
        let format = input.outputFormat(forBus: 0)
        let outputRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        guard format.channelCount > 0, outputRate >= 44_000, let spec = ChirpSpec(sampleRate: format.sampleRate),
              let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1),
              let processor = try? SonarProcessor(spec: spec),
              let fadeIn = Self.buffer(spec, format: mono, seconds: 1.5, fade: true),
              let loop = Self.buffer(spec, format: mono, seconds: 1, fade: false)
        else { throw Failure("Mikrofon ya da hoparlör şu an bu tiz sesi taşıyamıyor. Yeniden dene.", "The microphone or speaker cannot carry this high sound right now. Try again.") }

        let id = work.sync { () -> Int in
            session += 1
            processor.phoneMoving = moving
            self.processor = processor
            return session
        }
        let player = AVAudioPlayerNode()
        self.player = player
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: mono)
        player.volume = level
        let deliver: AVAudioNodeTapBlock = { [weak self] buffer, when in
            self?.receive(buffer, when, id)
        }
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 10), format: nil, block: deliver)
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self, weak engine] _ in
            // Hop off the notification's own queue: tearing the engine down inside it can deadlock.
            guard let self, let engine else { return }
            self.io.async { self.reconfigure(ifStill: engine) }
        }
        engine.prepare()
        do { try engine.start() } catch { throw Failure("Mikrofon başlatılamadı. Yeniden dene.", "Could not start the microphone. Try again.") }
        player.scheduleBuffer(fadeIn)
        player.scheduleBuffer(loop, at: nil, options: .loops)
        player.play()
    }

    /// Runs on the tap's delivery queue: copy, hand over, return.
    private func receive(_ buffer: AVAudioPCMBuffer, _ when: AVAudioTime, _ id: Int) {
        guard let channel = buffer.floatChannelData?[0], when.isSampleTimeValid else { return }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        let at = when.sampleTime
        work.async {
            guard self.session == id, let processor = self.processor else { return }
            let readings = processor.process(samples, sampleTime: at)
            if !readings.isEmpty { self.onReadings(readings) }
        }
    }

    /// The hardware changed its format under us and the engine has stopped. Rebuild a few times, then give up.
    private func reconfigure(ifStill changed: AVAudioEngine) {
        guard !isStopped, engine === changed else { return }
        close(leaves: false)
        restarts += 1
        guard restarts <= 3 else { close(); return onFailure(Phrase("Ses ayarı değişip duruyor. Yeniden başlat.", "The audio setup keeps changing. Start again.")) }
        do { try open() } catch { close(); onFailure((error as? Failure)?.reason ?? Phrase("Ses durdu. Yeniden başlat.", "The audio stopped. Start again.")) }
    }

    /// - Parameter leaves: false only when it opens again at once.
    private func close(leaves: Bool = true) {
        defer { if leaves, holdsDesk { holdsDesk = false; AudioDesk.shared.leave(.sonar) } }
        ramp?.cancel(); ramp = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        work.sync { session += 1; processor = nil }
        guard let engine else { return }
        if let player, engine.isRunning {
            // Let the mixer reach silence first; a hard cut is an audible click.
            player.volume = 0
            usleep(50_000)
            player.stop()
        }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil; player = nil
    }

    /// Nil when sound really leaves the phone's own speaker and comes back through its own microphone.
    static func routeProblem() -> Phrase? {
        let route = AVAudioSession.sharedInstance().currentRoute
        if let other = route.outputs.first(where: { $0.portType != .builtInSpeaker }) {
            return switch other.portType {
            case .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
                Phrase("Kulaklık bağlı. Bağlantısını kes, sonra başlat.", "Headphones are connected. Disconnect them, then start.")
            default: Phrase("Ses telefonun hoparlöründen çıkmıyor (\(other.portName)). Bağlantısını kes, sonra başlat.",
                            "The sound does not come from the phone’s speaker (\(other.portName)). Disconnect it, then start.")
            }
        }
        if route.outputs.isEmpty { return Phrase("Hoparlör bulunamadı. Yeniden dene.", "No speaker found. Try again.") }
        if route.inputs.contains(where: { $0.portType != .builtInMic }) {
            return Phrase("Harici mikrofon bağlı. Bağlantısını kes, sonra başlat.", "An external microphone is connected. Disconnect it, then start.")
        }
        return nil
    }

    /// A whole number of chirp periods, optionally fading in from silence.
    private static func buffer(_ spec: ChirpSpec, format: AVAudioFormat, seconds: Double, fade: Bool) -> AVAudioPCMBuffer? {
        let wave = spec.waveform
        let count = Int((seconds * spec.sampleRate / Double(spec.period)).rounded()) * spec.period
        guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let out = b.floatChannelData?[0] else { return nil }
        for i in 0..<count {
            let x = Float(i) / Float(count)
            out[i] = wave[i % spec.period] * (fade ? x * x * (3 - 2 * x) : 1)
        }
        b.frameLength = AVAudioFrameCount(count)
        return b
    }
}
#endif
