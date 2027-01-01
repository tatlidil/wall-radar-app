import Foundation
import RadarKit
import simd

public enum ContactPhase: Sendable, Equatable {
    /// No data yet, or the stream stopped.
    case noData
    /// Samples arrive, but too few per second to feel a knock.
    case tooSlow
    /// Somebody is holding or moving the phone.
    case handled
    /// Learning what quiet looks like, 0...1.
    case calibrating(Double)
    case listening
}

/// 50 ms of the live trace. 0 = usual quiet, 1 = detection threshold. Nil = nothing was measured.
public struct TraceBin: Sendable, Equatable {
    public var vibration: Float?
    public var sound: Float?
    /// The phone was moving, so this stretch says nothing about the wall.
    public var handled = false
    public static let duration = 0.05
}

/// What is known about steps through this very wall.
public enum WallTrust: Sendable, Equatable {
    /// Nobody has tried it out here.
    case untested
    /// A wall check at this spot let steps through.
    case proven
    /// A wall check here showed that steps get lost.
    case failed(WallCheck.Verdict)

    public init(_ check: WallCheck?) { self = check.map { $0.isPassed ? .proven : .failed($0.verdict) } ?? .untested }
}

/// Measured numbers since they were last asked for, for test data and the wall check. Nothing sound could be made of.
public struct ContactNumbers: Sendable, Equatable {
    /// g, over all axes, without gravity and slow swaying.
    public var peak = 0.0
    public var rms = 0.0
    /// Vibration near a few tones, lowest first, dB over 1 g².
    public var spectrum: [Double] = []
    /// Loudest 20 ms between 20 and 400 Hz, dBFS.
    public var soundLevel: Double?
    public var rate = 0.0
}

public struct ContactSnapshot: Sendable, Equatable {
    public var phase: ContactPhase
    /// Newest vibration sample, seconds since boot.
    public var time: Double
    /// Oldest first, ending at `time`.
    public var trace: [TraceBin]
    /// Impulses inside the trace, oldest first. A new one appears about 0.6 s late, after the handling check.
    public var impulses: [Impulse]
    /// Beats of a faint rhythm inside the trace that were not strong enough to be impulses of their own.
    public var faintBeats: [Double]
    /// The most recent train; may be over. Compare `end` with `time`.
    public var train: StepTrain?
    /// 0...1, 0.5 = detection threshold.
    public var motion: Double
    /// How much `motion` deserves to count while something is felt.
    public var confidence: Double
    /// How much silence deserves to count. Lower than `confidence` once the wall shakes more than at calibration:
    /// strong knocks still stand out, but faint ones drown.
    public var quietConfidence: Double
    /// What `confidence` would be if a strong step were felt now.
    public var possibleConfidence: Double
    /// All that is felt now is one single knock.
    public var isLone: Bool
    public var wall: WallTrust
    /// Microphone samples are arriving and are not digital silence.
    public var microphoneLive: Bool
    public var isLyingFlat: Bool
    /// The wall shakes much more than at calibration, so faint steps will be missed.
    public var isNoisierThanCalibrated: Bool
    /// The same against the quiet of the wall check, for a machine that ran already when quiet was learned: what that check proved
    /// does not hold while it runs.
    public var isNoisierThanChecked = false
    /// Faint steps may be missed right now, whatever the wall lets through otherwise.
    public var isShaky: Bool { isNoisierThanCalibrated || isNoisierThanChecked }

    public static let empty = ContactSnapshot(phase: .noData, time: 0, trace: [], impulses: [], faintBeats: [], train: nil, motion: 0,
                                              confidence: 0, quietConfidence: 0, possibleConfidence: 0, isLone: false, wall: .untested, microphoneLive: false, isLyingFlat: false, isNoisierThanCalibrated: false)
    /// The train is still going on.
    public var isTrainActive: Bool { train.map { time - $0.end < ContactPipeline.holdTime } ?? false }

    /// What this moment may claim to the rest of the app. Call it only in the `listening` phase.
    public func evidence(at time: TimeInterval, sound: HouseholdSound?, simulated: Bool) -> Evidence {
        Evidence(kind: .contact, time: time, motion: motion, confidence: confidence, detail: Phrase { ContactWording.detail(self, sound: sound) },
                 simulated: simulated, quietConfidence: quietConfidence, possibleConfidence: possibleConfidence, isLone: isLone)
    }
}

/// Turns raw accelerometer, gyro and microphone samples into impulses, rhythm and one motion value.
/// Not thread-safe: call it from one serial queue. Audio is reduced to 5 ms loudness values on arrival; no samples are kept.
public final class ContactPipeline {
    public static let traceSeconds = 12.0
    /// An impulse waits this long, so that the start of a hand grabbing the phone can be thrown away.
    static let commitDelay = 0.6
    /// How long after the last impulse the reading stays up. Longer than the longest gap in a train plus the commit delay.
    public static let holdTime = 2.5
    /// Same knock in both sensors. Covers tap buffer timing error and the slower path through air.
    static let coincidence = 0.08
    /// Silence of a wall that nobody has seen passing steps on is worth this much: too little to be called calm, also together with
    /// the radio.
    static let unprovenQuiet = 0.1

    /// Decides what silence is worth. Set it from the wall check of this spot.
    public var wall = WallTrust.untested
    /// Vibration of the quiet wall during that check, g rms. nil or 0 = not known.
    public var checkedNoise: Double?

    private var handling = HandlingDetector()
    private var vibration = ImpulseDetector(.motion)
    private var sound = ImpulseDetector(.sound)

    // Vibration path
    /// Delivery rate the filters were made for. 0 = not measured yet or too slow to work with.
    private(set) var motionRate = 0.0
    private var rateBlock: (start: Double, count: Int)?
    private var lastBlockRate: Double?
    /// First of a run of samples that could not be used although the phone rested.
    private var unusableSince: Double?
    private var bank = VibrationBank(rate: 100)
    private var finder: RhythmFinder?
    private var machines = MachineMemory()
    /// Last beat of a faint rhythm that a machine made.
    private var faintMachine = -Double.infinity
    /// Plain strength of the shaking, to notice that the place got noisier than it was at calibration.
    private var shaking = RobustBaseline()
    private var shakingAtCalibration: Double?
    private var shakingMean = MovingMean(count: 3)
    private static let longestStep = 0.3
    static let shortestWalk = 1.2
    private var loudSince: Double?
    private var lastMotion: Double?
    private var warmUntil = 0.0

    // Sound path
    private var audioRate = 0.0
    private var audioFilters: [Biquad] = []
    private var blockSize = 0, blockFill = 0, blockEnergy = 0.0
    private var audioMean = MovingMean(count: 4)
    private var audioExpected: Double?
    private var audioWarmUntil = 0.0
    private var lastAudio = -Double.infinity

    private var numbers = ContactNumbers()
    private var numbersEnergy = 0.0, numbersCount = 0

    private var pending: [Impulse] = []
    private var impulses: [Impulse] = []
    private var blindUntil = -Double.infinity
    private var listeningSince: Double?
    private var bins: [(index: Int, bin: TraceBin)]
    private static let binCount = Int((traceSeconds / TraceBin.duration).rounded())

    public init() { bins = Array(repeating: (Int.min, TraceBin()), count: Self.binCount) }

    // MARK: Vibration

    /// - Parameters:
    ///   - time: seconds since boot
    ///   - acceleration: gravity included, in g
    ///   - rotation: rad/s
    public func addMotion(time: Double, acceleration: SIMD3<Double>, rotation: SIMD3<Double>) {
        if let last = lastMotion {
            guard time > last else { return }
            if time - last > 0.15 {
                rateBlock = nil; lastBlockRate = nil
                if motionRate > 0 { restartMotion(at: time, acceleration) }
            }
        }
        lastMotion = time

        let wasHandled = handling.isHandled
        handling.push(time: time, acceleration: acceleration, rotation: rotation)
        if handling.isHandled {
            // Everything not yet committed may be the hand arriving, not the wall.
            pending.removeAll()
            blindUntil = time; listeningSince = nil
            if !wasHandled { finder?.restart() }
            if handling.isMoving { mark(time) { $0.handled = true; $0.vibration = nil; $0.sound = nil } }
        } else if wasHandled {
            vibration.interrupt(); sound.interrupt()
            if handling.needsCalibration {
                learnAgain(); sound.recalibrate(); handling.calibrationRestarted()
            }
        }

        followRate(time, acceleration)
        if handling.isHandled { unusableSince = nil }
        else if motionRate > 0, time >= warmUntil { unusableSince = nil }
        else if unusableSince == nil { unusableSince = time }
        guard motionRate > 0 else { return }
        let moved = bank.filter(acceleration), strength = simd_length_squared(moved)
        let mean = shakingMean.push(strength)
        guard !handling.isHandled, time >= warmUntil else { commit(upTo: time); return }
        numbers.peak = max(numbers.peak, strength.squareRoot()); numbersEnergy += strength; numbersCount += 1
        shaking.push(10 * log10(mean + 1e-12), at: time)
        let at = time - bank.lag, level = bank.level
        // A step is no part of quiet, or a long walk would hide itself. Whatever lasts longer is.
        let isLoud = vibration.isCalibrated && (vibration.relative(level) ?? 0) > 0.6
        loudSince = isLoud ? loudSince ?? time : nil
        if !isLoud || time - (loudSince ?? time) > Self.longestStep { bank.learnQuiet() }
        let hit = vibration.push(level: level, at: at)
        if let r = vibration.relative(level) { mark(at) { $0.vibration = max($0.vibration ?? 0, Float(r)) } }
        if vibration.isCalibrated {
            if listeningSince == nil { listeningSince = time }
            if shakingAtCalibration == nil { shakingAtCalibration = shaking.center }
            finder?.push(bank, at: at)
        }
        if let hit { pending.append(Impulse(time: hit.time, source: .vibration, excess: hit.excess, vibrationLevel: hit.level)) }
        commit(upTo: time)
    }

    /// Forgets what quiet was, for a place that got louder or quieter for good.
    public func relearn() {
        learnAgain(); sound.recalibrate(); pending.removeAll(); listeningSince = nil; blindUntil = lastMotion ?? blindUntil
    }

    private func learnAgain() {
        vibration.recalibrate(); bank.forgetQuiet(); shaking.reset(); shakingAtCalibration = nil; finder?.restart()
    }

    /// The numbers since the last call.
    public func takeNumbers() -> ContactNumbers {
        var n = numbers
        n.rms = numbersCount > 0 ? (numbersEnergy / Double(numbersCount)).squareRoot() : 0
        n.spectrum = motionRate > 0 && numbersCount > 0 ? bank.spectrum : []
        n.rate = motionRate
        numbers = ContactNumbers(); numbersEnergy = 0; numbersCount = 0
        return n
    }

    /// Filters need the real delivery rate. Core Motion only promises "up to" what was asked, and a second motion
    /// manager in the app may change it at any time, so it is measured all along. The rate is samples over time in blocks
    /// of a second, which uneven spacing does not disturb. A new one counts once two blocks in a row agree on it.
    private func followRate(_ time: Double, _ a: SIMD3<Double>) {
        guard var block = rateBlock else { rateBlock = (time, 0); return }
        block.count += 1
        rateBlock = block
        let span = time - block.start
        let first = motionRate == 0 && lastBlockRate == nil
        guard first ? block.count >= 24 : span >= 1 else { return }
        let rate = Double(block.count) / span, before = lastBlockRate
        rateBlock = (time, 0); lastBlockRate = rate
        if first { if rate > Self.slowestRate { useRate(rate, time, a) } ; return }
        guard let before, abs(rate / before - 1) < 0.1, motionRate == 0 || abs(rate / motionRate - 1) > 0.15 else { return }
        let wasReady = motionRate > 0
        useRate((rate + before) / 2, time, a)
        // Another rate lets another share of the sensor's noise through, so quiet has to be learned again.
        if wasReady { pending.removeAll(); learnAgain(); listeningSince = nil; blindUntil = time }
    }
    private static let slowestRate = 30.0

    private func useRate(_ rate: Double, _ time: Double, _ a: SIMD3<Double>) {
        guard rate > Self.slowestRate else { motionRate = 0; return }
        motionRate = rate
        bank = VibrationBank(rate: rate)
        finder = RhythmFinder(channels: bank.count)
        shakingMean = MovingMean(count: max(2, Int((rate * 0.03).rounded())))
        restartMotion(at: time, a)
    }

    private func restartMotion(at time: Double, _ a: SIMD3<Double>) {
        bank.restart(at: a); finder?.restart()
        shakingMean.reset(); vibration.interrupt()
        warmUntil = time + 0.2
        blindUntil = max(blindUntil, time)
    }

    // MARK: Sound

    /// - Parameter time: host time of the first sample, seconds since boot.
    public func addSound(_ samples: UnsafeBufferPointer<Float>, rate: Double, time: Double) {
        guard rate >= 4000, !samples.isEmpty else { return }
        if rate != audioRate {
            audioRate = rate
            blockSize = Int((rate * 0.005).rounded())
            audioExpected = nil
        }
        if audioExpected.map({ abs($0 - time) > 0.05 }) ?? true {
            // 20-400 Hz: thumps through a wall. Voices reach into this band too; the detector's rise-time test rejects most of them.
            audioFilters = [Biquad(.highPass, cutoff: 20, rate: rate), Biquad(.highPass, cutoff: 20, rate: rate),
                            Biquad(.lowPass, cutoff: 400, rate: rate), Biquad(.lowPass, cutoff: 400, rate: rate)]
            blockFill = 0; blockEnergy = 0
            audioMean.reset(); sound.interrupt()
            audioWarmUntil = time + 0.2
        }
        audioExpected = time + Double(samples.count) / rate

        var alive = false
        for (i, x) in samples.enumerated() {
            if x != 0 { alive = true }
            var v = Double(x)
            for s in audioFilters.indices { v = audioFilters[s].process(v) }
            blockEnergy += v * v
            blockFill += 1
            if blockFill == blockSize {
                addLoudness(blockEnergy / Double(blockSize), at: time + Double(i + 1) / rate - 0.01)
                blockFill = 0; blockEnergy = 0
            }
        }
        // A muted microphone delivers exact zeros; a real one never does.
        if alive { lastAudio = max(lastAudio, time + Double(samples.count) / rate) }
    }

    private func addLoudness(_ energy: Double, at time: Double) {
        let mean = audioMean.push(energy)
        // Without the accelerometer nobody knows whether the phone is being handled.
        guard !handling.isHandled, let lastMotion, time - lastMotion < 1, time >= audioWarmUntil, time > blindUntil + 0.1 else { return }
        let level = 10 * log10(mean + 1e-11) // floor -110 dBFS
        numbers.soundLevel = max(numbers.soundLevel ?? -.infinity, level)
        let hit = sound.push(level: level, at: time)
        if let r = sound.relative(level) { mark(time) { $0.sound = max($0.sound ?? 0, Float(r)) } }
        if vibration.isCalibrated, let hit {
            pending.append(Impulse(time: hit.time, source: .sound, excess: hit.excess, soundLevel: hit.level))
        }
    }

    // MARK: Fusion

    private func commit(upTo time: Double) {
        while let i = pending.indices.min(by: { pending[$0].time < pending[$1].time }), pending[i].time <= time - Self.commitDelay {
            let new = pending.remove(at: i)
            if new.source == .vibration, let l = new.vibrationLevel, !vibration.standsOut((new.time, l)) { continue }
            merge(new)
        }
        if let first = impulses.first, time - first.time > 90 { impulses.removeAll { time - $0.time > 60 } }
    }

    private func merge(_ new: Impulse) {
        let near = impulses.indices.suffix(4).filter { abs(impulses[$0].time - new.time) < ImpulseDetector.Settings.motion.refractory }
        guard let i = near.min(by: { abs(impulses[$0].time - new.time) < abs(impulses[$1].time - new.time) }) else {
            impulses.append(new); impulses.sort { $0.time < $1.time }
            return
        }
        // Too close to be another footfall. Only a true coincidence counts as seen by both.
        guard impulses[i].source != new.source, impulses[i].source != .both,
              abs(impulses[i].time - new.time) <= Self.coincidence else { return }
        impulses[i].source = .both
        impulses[i].excess = max(impulses[i].excess, new.excess)
        impulses[i].vibrationLevel = impulses[i].vibrationLevel ?? new.vibrationLevel
        impulses[i].soundLevel = impulses[i].soundLevel ?? new.soundLevel
    }

    // MARK: Output

    /// - Parameter now: seconds since boot
    public func snapshot(now: Double) -> ContactSnapshot {
        guard let time = lastMotion else { return .empty }
        let phase: ContactPhase = now - time > 1 ? .noData : handling.isMoving ? .handled
            : unusableSince.map { time - $0 > 1 } ?? false ? .tooSlow
            : handling.isHandled ? .calibrating(0) : vibration.isCalibrated ? .listening : .calibrating(vibration.progress)
        let last = index(time), firstBin = last - Self.binCount + 1
        let trace = (firstBin...last).map { i -> TraceBin in
            let slot = bins[slot(i)]
            return slot.index == i ? slot.bin : TraceBin()
        }
        let visible = impulses.filter { $0.time >= Double(firstBin) * TraceBin.duration }
        let train = train(at: time)
        let micLive = now - lastAudio < 1
        var out = ContactSnapshot(phase: phase, time: time, trace: trace, impulses: visible, faintBeats: [], train: train, motion: 0, confidence: 0,
                                  quietConfidence: 0, possibleConfidence: 0, isLone: false, wall: wall, microphoneLive: micLive,
                                  isLyingFlat: handling.isLyingFlat, isNoisierThanCalibrated: false)
        if let beats = finder?.rhythm?.beats, train?.isFaint == true {
            out.faintBeats = beats.filter { b in b >= Double(firstBin) * TraceBin.duration && !visible.contains { abs($0.time - b) < 0.1 } }
        }
        guard phase == .listening else { return out }
        let rise = shakingAtCalibration.map { shaking.center - $0 } ?? 0
        let sinceCheck = checkedNoise.map { $0 > 0 ? shaking.center - 20 * log10($0) : 0 } ?? 0
        out.isNoisierThanCalibrated = rise > 6
        out.isNoisierThanChecked = sinceCheck > 6
        let age = min(1, (time - (listeningSince ?? time)) / 20)
        (out.motion, out.isLone) = judge(at: time, trace: trace, train: out.isTrainActive ? train : nil, isYoung: age < 1)
        // Weights, not measured accuracy: young baseline, one sensor instead of two, noisy place.
        let full = micLive && sound.isCalibrated ? 1 : 0.7, usual = (0.5 + 0.5 * age) * full
        // In a shaky place a knock counts by how far it stands above the shaking; silence counts less from 3 dB on, and
        // at 6 dB it no longer reaches what fusion needs to call a place calm.
        let felt = impulses.filter { time - $0.time < Self.holdTime && $0.source != .sound }.map(\.excess).max() ?? 0
        out.confidence = usual * (out.isNoisierThanCalibrated ? 0.6 + 0.4 * min(1, felt / 6) : 1)
        out.quietConfidence = usual * (1 - 0.5 * min(1, max(0, (max(rise, sinceCheck) - 3) / 3)))
        if wall != .proven { out.quietConfidence = min(out.quietConfidence, Self.unprovenQuiet) }
        // Shaking lowers `confidence` only until something is felt, and a young baseline ripens by itself in seconds.
        out.possibleConfidence = full
        return out
    }

    /// Beats that stand out one by one, or else beats that only do so together.
    private func train(at time: Double) -> StepTrain? {
        var clear = TrainAnalyzer.latest(in: impulses, brokenAfter: blindUntil).flatMap { time - $0.end < 30 ? $0 : nil }
        if let t = clear, t.cadence != nil, t.felt < 2, t.count >= 5, let finder {
            let beats = impulses.filter { $0.time >= t.start }.suffix(TrainAnalyzer.window).map(\.time)
            clear?.isVouched = finder.score(at: beats) >= RhythmFinder.vouched
        }
        let faint = finder?.rhythm.flatMap { f in time - f.end < 30 ? TrainAnalyzer.train(of: f, heard: impulses.filter { $0.source != .vibration }) : nil }
        func isActive(_ t: StepTrain) -> Bool { time - t.end < Self.holdTime }
        var best = clear ?? faint
        if let c = clear, let f = faint {
            let isEnough = c.cadence != nil && c.isFelt
            best = isActive(c) == isActive(f) ? (isEnough ? c : f) : isActive(c) ? c : f
        }
        // A clock on the wall is heard more precisely than it is felt, so both teach.
        for t in [clear, faint] { if let t, let hz = t.cadence, t.isTooEven { machines.learn(hz, isFelt: t.isFelt, at: t.end) } }
        if let t = best, let hz = t.cadence {
            let beats = t.isFaint ? finder?.rhythm?.beats ?? [] : impulses.filter { $0.time >= t.start }.map(\.time)
            best?.isKnownMachine = machines.knows(hz, isFaint: t.isFaint, at: t.end) || machines.explains(beats.suffix(TrainAnalyzer.window))
        }
        if let t = best, t.isFaint, t.isMachineLike { faintMachine = max(faintMachine, t.end) }
        return best
    }

    /// 0...1 with 0.5 as the threshold, and whether one single knock is all there is. The steps in between follow fusion: up to
    /// 0.56 is a hint and never more, about 0.65 and up is certain if the sensor is.
    private func judge(at time: Double, trace: [TraceBin], train: StepTrain?, isYoung: Bool) -> (Double, isLone: Bool) {
        let recent = impulses.filter { time - $0.time < Self.holdTime }, felt = impulses.filter { time - $0.time < 10 && $0.source != .sound }
        var score = 0.0
        for i in recent {
            let strength = 1 - exp(-i.excess / 10)
            // A low-frequency sound may come from this side of the wall, so alone it stays below. So does a single knock hardly
            // over the threshold: the sensor's own noise makes about four of those an hour.
            let isDoubtful = i.source == .sound || i.source == .vibration && i.excess < 1 && felt.count == 1
            score = max(score, isDoubtful ? 0.45 : 0.5 + 0.05 * strength + (i.source == .both ? 0.01 : 0))
        }
        // One of the beats of a machine, probably.
        if score > 0.45, machines.isNear(time) { score = 0.45 }
        var isLone = score >= 0.5 && felt.count == 1
        if let train, train.cadence != nil {
            if train.isMachineLike, train.isFelt { return (min(max(score, 0.4), 0.45), false) }
            if train.isFaint {
                // What was there from the first moment on may be a clock, and few beats cannot tell. A machine
                // read at another pace is still no walk, unless beats of somebody else stand out as well.
                let isSameMachine = train.end - faintMachine <= Self.holdTime && machines.explains(felt.map(\.time))
                let isClear = (finder?.rhythm?.score ?? 0) >= RhythmFinder.certain && !isYoung && !isSameMachine
                score = max(score, isClear ? 0.7 : 0.54); isLone = false
            } else if train.isFelt {
                // The four axles of a lorry are over in a second; whoever walks takes the next step.
                let s = train.end - train.start < Self.shortestWalk ? 0.56 : recent.map { i in 0.6 + 0.3 * (1 - exp(-i.excess / 10)) + (i.source == .both ? 0.1 : i.source == .sound ? -0.05 : 0) }.max() ?? 0
                score = max(score, s); isLone = false
            } else if train.isUneven, !train.isMachineLike {
                // Steps that only the microphone hears: a hint. One of them also felt in the wall makes it more.
                score = max(score, train.felt > 0 && train.coincident > 0 ? 0.62 : 0.49)
                if train.felt > 0, train.coincident > 0 { isLone = false }
            }
        } else if !recent.isEmpty, Self.areSeveralSteps(felt.map(\.time).filter { !machines.explains($0) }) {
            score = max(score, 0.68)
        }
        // Below the threshold: how close the last half second of vibration came.
        let level = trace.suffix(10).compactMap(\.vibration).max().map(Double.init) ?? 0
        return (min(1, max(score, 0.45 * min(1, level))), isLone)
    }

    /// Beats without a rhythm that still are no lorry and no slammed door: five, apart from each other, within ten seconds.
    static func areSeveralSteps(_ times: [Double]) -> Bool {
        var apart = 0, last = -Double.infinity
        for t in times where t - last > 0.35 { apart += 1; last = t }
        return apart >= 5 && (times.last ?? 0) - (times.first ?? 0) >= 3
    }

    private func index(_ time: Double) -> Int { Int((time / TraceBin.duration).rounded(.down)) }
    private func slot(_ i: Int) -> Int { ((i % Self.binCount) + Self.binCount) % Self.binCount }
    private func mark(_ time: Double, _ change: (inout TraceBin) -> Void) {
        let i = index(time), s = slot(i)
        if bins[s].index > i { return }
        if bins[s].index != i { bins[s] = (i, TraceBin()) }
        change(&bins[s].bin)
    }
}
