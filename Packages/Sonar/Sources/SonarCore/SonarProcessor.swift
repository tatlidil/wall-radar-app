import Accelerate
import Foundation

/// Microphone samples in, readings out. Not thread-safe: confine it to one serial queue.
///
/// Every 40 ms, over the newest 80 ms (one chirp period):
///  1. circular matched filter over the chirp band, giving one complex echo profile;
///  2. align time zero, phase and level to the direct speaker-to-microphone path. This removes clock drift,
///     output glitches and volume changes from everything that follows;
///  3. subtract the mean of the last `backgroundFrames` profiles, leaving echoes that changed, and cut out clicks
///     (keys, dishes), which are short in time while an echo of the chirp is long;
///  4. compare with the quiet level learned at start and with this period's own noise (ordered-statistic CFAR);
///  5. follow the strongest echo over time.
public final class SonarProcessor {
    public struct Settings: Sendable {
        /// Below this the direct sound and its ringing hide everything.
        public var minRange = 0.4
        public var maxRange = 6.0
        public var calibrationSeconds = 4.0
        public var rows = 112
        public init() {}
    }

    public let spec: ChirpSpec
    public let settings: Settings
    /// Set by the owner from the motion sensors. While true the sonar is blind.
    public var phoneMoving = false

    /// Distance shown by the first and one past the last profile row.
    public var displayedRange: ClosedRange<Double> {
        Double(lo) * spec.metresPerBin ... Double(hi) * spec.metresPerBin
    }

    // MARK: fixed tables
    private let P: Int, H: Int, G: Int, M: Int, lo: Int, hi: Int
    private let forward: vDSP.DiscreteFourierTransform<Float>
    private let inverse: vDSP.DiscreteFourierTransform<Float>
    private let gridForward: vDSP.DiscreteFourierTransform<Float>
    private let tr: [Float], ti: [Float]                 // conj(template) / energy, band bins only
    private let ur: [Float], ui: [Float]                 // template phase only: undoes the compression
    private let probeBins: [Float]                       // band bins at which the direct path is compared
    private let probeCos: [Float], probeSin: [Float]     // [probe * gate]
    private let zeros: [Float]
    private static let gate = -4...8
    private static let probes = 16

    // MARK: input framing
    /// High-pass applied before cutting periods. Without it speech, cut off at a period edge, leaks into the band
    /// and looks like a click.
    private let highPass: [Float]
    private var history: [Float]
    private var pending: [Float] = [], pendingRaw: [Float] = []
    private var nextSample: Int64?
    private var origin: Int64 = 0
    private var skip = 0
    private var frameIndex = 0
    /// The newest period. Halves are replaced in turn, so a sound that repeats every period always looks the same.
    private var window: [Float]
    private var windowClips = [0, 0]
    private var windowHalves = 0

    // MARK: lock on the direct path
    private var locked = false
    private var lockDelay = 0.0
    private var candidates: [Int] = []
    private var seekFrames = 0
    private var refR = [Float](), refI = [Float]()
    private var refAmplitude: Float = 1
    private var lastGain: Float = 0
    private var shifted = 0, weak = 0, mismatched = 0
    private var dropHistory: [Bool] = [], clipHistory: [Bool] = []

    // MARK: background and detection
    private static let backgroundFrames = 20
    private static let smoothing = 3
    private var ring: [(half: Int, band: Band)] = []
    private var powers: [[Float]] = []
    /// When each of `powers` was measured.
    private var heard: [Double] = []
    private var floor: [Float] = []
    /// Loudness of the direct path for which `floor` holds.
    private var floorLevel: Float = 1
    /// Loudness at calibration. A louder chirp also makes small things audible that were never learned as normal.
    private var calibratedLevel: Float = 1
    private var isLouder: Bool { !calibrating && floorLevel > calibratedLevel * Self.levelStep }
    /// Loudness and plain noise lately: a second, after the time the background needs to forget the old loudness.
    private var recent: [(level: Float, noise: Float)] = []
    private static let levelFrames = backgroundFrames + 25
    /// 1 dB in amplitude.
    private static let levelStep: Float = 1.122
    private var threshold: Float = 10
    private var quietPeak: Float = 3
    private var quality = 1.0
    private var disturbed = false
    private var calibrating = true
    private var calibration: [[Float]] = [], calibrationLevels: [Float] = []
    private var calibrationFrames = 0
    private var movedFrames = 0
    private var tracker: RangeTracker
    private var heldProfile = [Float](), heldPeak: Float = 0, heldRise: Float = 1
    private static let publishEvery = 3

    // MARK: reach
    /// Echo of a standing adult at 1 m relative to the direct path: a cross-section of 0.5 m² and a microphone 2 to 3 cm from the
    /// speaker. An estimate, not measured on a phone; a small animal sends back much less.
    public static let personEcho = 0.006
    /// Echo power over the threshold that the tracker needs to follow it without gaps. Measured with `RoomSimulator`.
    private static let reachMargin: Float = 2.5
    private var reach: Double?
    /// What is said: half metres, rounded down, changed only when it is clearly another one.
    private var shownReach: Double?

    public init(spec: ChirpSpec, settings: Settings = Settings()) throws {
        self.spec = spec; self.settings = settings
        P = spec.period; H = spec.hop; G = spec.gridCount; M = spec.binCount
        lo = max(12, Int((settings.minRange / spec.metresPerBin).rounded(.up)))
        // Stay clear of the wrap-around, where the next chirp's direct sound sits.
        hi = min(Int(settings.maxRange / spec.metresPerBin), G - 24)
        forward = try .init(count: P, direction: .forward, transformType: .complexComplex, ofType: Float.self)
        inverse = try .init(count: G, direction: .inverse, transformType: .complexComplex, ofType: Float.self)
        gridForward = try .init(count: G, direction: .forward, transformType: .complexComplex, ofType: Float.self)
        zeros = [Float](repeating: 0, count: P)
        window = zeros
        highPass = Self.highPassKernel(cutoff: (spec.f0 - 2600) / spec.sampleRate)
        history = [Float](repeating: 0, count: highPass.count - 1)
        let c = forward.transform(real: spec.waveform, imaginary: zeros)
        let band = spec.firstBin..<(spec.firstBin + M)
        let re = Array(c.real[band]), im = Array(c.imaginary[band])
        let energy = vDSP.sumOfSquares(re) + vDSP.sumOfSquares(im)
        tr = vDSP.divide(re, energy); ti = vDSP.divide(im, -energy)
        let size = zip(re, im).map { max(hypot($0, $1), .leastNormalMagnitude) }
        ur = vDSP.divide(re, size); ui = vDSP.divide(im, size)

        let m = Float(M)
        probeBins = (0..<Self.probes).map { m * (0.2 + 0.6 * Float($0) / Float(Self.probes - 1)) }
        var pc = [Float](), ps = [Float]()
        for b in probeBins { for g in Self.gate {
            let a = -2 * Float.pi * b * Float(g) / Float(spec.gridCount)
            pc.append(cos(a)); ps.append(sin(a))
        } }
        probeCos = pc; probeSin = ps
        tracker = RangeTracker(velocityCoupling: spec.dopplerRangeCoupling)
    }

    /// Learn the quiet level again.
    public func recalibrate() {
        calibrating = true; calibration.removeAll(); calibrationLevels.removeAll(); calibrationFrames = 0
        tracker.reset(); powers.removeAll(); heard.removeAll()
        reach = nil; shownReach = nil
    }

    /// `sampleTime` is the microphone clock position of the first sample. Gaps are detected from it.
    public func process(_ samples: [Float], sampleTime: Int64) -> [SonarReading] {
        var out: [SonarReading] = []
        if let expected = nextSample {
            let gap = sampleTime - expected
            if gap < 0 || gap > Int64(spec.sampleRate) * 2 {
                restart(at: sampleTime)
            } else if gap > 0 {
                dropPending()
                let into = Int((sampleTime - origin) % Int64(H))
                skip = into == 0 ? 0 : H - into
                frameIndex = Int((sampleTime - origin + Int64(H - 1)) / Int64(H))
            }
        } else { restart(at: sampleTime) }
        nextSample = sampleTime + Int64(samples.count)

        let padded = history + samples
        var filtered = [Float](repeating: 0, count: samples.count)
        // The variant that returns an array is one sample short.
        if !samples.isEmpty { vDSP.convolve(padded, withKernel: highPass, result: &filtered) }
        history = Array(padded.suffix(highPass.count - 1))
        let n = min(skip, samples.count)
        skip -= n
        pending.append(contentsOf: filtered.dropFirst(n)); pendingRaw.append(contentsOf: samples.dropFirst(n))
        var start = 0
        while pending.count - start >= H {
            let half = frameIndex % 2
            windowClips[half] = pendingRaw[start..<start + H].reduce(0) { abs($1) >= 0.985 ? $0 + 1 : $0 }
            window.replaceSubrange(half * H..<(half + 1) * H, with: pending[start..<start + H])
            windowHalves += 1
            start += H; frameIndex += 1
            if let r = analyse(window, clipped: windowClips[0] + windowClips[1]) { out.append(r) }
        }
        pending.removeFirst(start); pendingRaw.removeFirst(start)
        return out
    }

    private func restart(at t: Int64) {
        origin = t; frameIndex = 0; skip = 0; dropPending()
        tracker.reset(); unlock()
    }

    private func dropPending() {
        pending.removeAll(keepingCapacity: true); pendingRaw.removeAll(keepingCapacity: true)
        history = [Float](repeating: 0, count: highPass.count - 1)
        windowHalves = 0
    }

    /// Linear-phase Blackman-windowed sinc, so every echo is delayed equally. `cutoff` is a fraction of the sample rate.
    private static func highPassKernel(cutoff: Double) -> [Float] {
        let half = 31
        return (-half...half).map { k in
            let w = 0.42 + 0.5 * cos(.pi * Double(k) / Double(half + 1)) + 0.08 * cos(2 * .pi * Double(k) / Double(half + 1))
            let low = k == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * Double(k)) / (.pi * Double(k))
            return Float(w * ((k == 0 ? 1 : 0) - low))
        }
    }

    private func unlock() {
        locked = false; candidates.removeAll(); seekFrames = 0; shifted = 0; weak = 0; mismatched = 0; lastGain = 0
        clearBackground()
    }

    private func clearBackground() {
        ring.removeAll(keepingCapacity: true); powers.removeAll(); heard.removeAll(); recent.removeAll()
        heldProfile.removeAll()
    }

    // MARK: one evaluation

    private func analyse(_ x: [Float], clipped: Int) -> SonarReading? {
        let time = Double(frameIndex) * spec.frameDuration
        if phoneMoving {
            movedFrames += 1
            tracker.reset(); clearBackground(); lastGain = 0
            return emit(time, .phoneMoving)
        }
        if movedFrames > 0 {
            // A nudge keeps the quiet level; a move to another spot needs a new one.
            if movedFrames > 25 + Int(0.6 / spec.frameDuration) { recalibrate() }
            movedFrames = 0
            unlock()
        }

        guard windowHalves >= 2 else { return locked ? hold(time) : blind(time, seekFrames > 50 ? .directPathLost : .seekingDirectPath) }

        let isClipped = clipped > 3
        push(&clipHistory, isClipped)
        if isClipped {
            return clipHistory.filter { $0 }.count >= 8 ? blind(time, .clipping) : hold(time)
        }

        // 1. matched filter
        let X = forward.transform(real: x, imaginary: zeros)
        var echo = Band(M)
        let step = 2 * Double.pi * lockDelay / Double(P)
        for i in 0..<M {
            let a = X.real[spec.firstBin + i], b = X.imaginary[spec.firstBin + i]
            let re = a * tr[i] - b * ti[i], im = a * ti[i] + b * tr[i]
            let ph = step * Double(spec.firstBin + i)
            let c = Float(cos(ph)), s = Float(sin(ph))
            echo.re[i] = re * c - im * s; echo.im[i] = re * s + im * c
        }
        var h = grid(echo)
        let power = vDSP.add(multiplication: (h.re, h.re), multiplication: (h.im, h.im))
        let peak = Int(vDSP.indexOfMaximum(power).0)
        let median = quantile(power, 0.5)

        // 2a. find the direct path: the strongest arrival, in the same place three periods running
        let audible: Float = 63 // 18 dB. The highest of 480 pure-noise bins sits near 10 dB.
        guard locked else {
            seekFrames += 1
            if power[peak] > audible * max(median, .leastNormalMagnitude) {
                if let last = candidates.last, circular(peak, last) > 1 { candidates.removeAll() }
                candidates.append(peak)
            } else { candidates.removeAll() }
            if candidates.count >= 3 {
                lockDelay += Double(peak * spec.gridStride)
                lockDelay.formTruncatingRemainder(dividingBy: Double(P))
                locked = true; refR.removeAll(); candidates.removeAll()
            }
            return blind(time, seekFrames > 50 ? .directPathLost : .seekingDirectPath)
        }

        // 2b. is it still where it was?
        var here: Float = 0
        for g in -3...3 { here = max(here, power[(g + G) % G]) }
        if here < audible * max(median, .leastNormalMagnitude) {
            weak += 1
            if weak >= 5 { unlock(); seekFrames = 51; return blind(time, .directPathLost) }
            return hold(time)
        }
        weak = 0
        if power[peak] > 4 * here {
            shifted += 1
            if shifted >= 3 { unlock(); return blind(time, .settling) }
            return hold(time)
        }
        shifted = 0

        // 2c. level, phase and fine delay against the stored direct path
        var fit = align(h, setReference: here)
        // 3. background. A plain mean over 0.8 s forgets completely, so somebody who stood still and then left
        // does not leave a lasting ghost as an exponential average would.
        // Only evaluations cut at the same place in the period are comparable: with a drifting clock the seam between
        // the newest and the oldest sample splits an echo differently in the other half.
        let half = frameIndex % 2
        let alike = ring.filter { $0.half == half }.map(\.band)
        let full = ring.count >= Self.backgroundFrames && alike.count >= Self.backgroundFrames / 4
        var mean = Band(M), loudClick = false
        if full {
            for b in alike { mean.re = vDSP.add(mean.re, b.re); mean.im = vDSP.add(mean.im, b.im) }
            mean.re = vDSP.divide(mean.re, Float(alike.count)); mean.im = vDSP.divide(mean.im, Float(alike.count))
            // A click also disturbs the level estimate, so remove it and fit again.
            for _ in 0..<2 {
                guard fit.gain > 0, let click = clickPart(of: fit.apply(echo) - mean) else { break }
                loudClick = loudClick || click.loud
                echo = echo - fit.undo(click.part)
                h = grid(echo)
                fit = align(h, setReference: here)
            }
        }
        let jump = lastGain > 0 ? abs(fit.gain / lastGain - 1) : 0
        lastGain = fit.gain
        if fit.likeness < 0.9 {
            // Something now sits right at the phone. If it stays, accept it as the new normal.
            mismatched += 1
            if mismatched >= 10 { unlock() }
        } else { mismatched = 0 }
        let bad = loudClick || jump > 0.06 || !(fit.likeness >= 0.9) || !fit.gain.isFinite || fit.gain <= 0
        push(&dropHistory, bad)
        if bad { return dropHistory.filter { $0 }.count >= 13 ? blind(time, .unstable) : hold(time) }

        let steady = fit.apply(echo)
        // Follow clock drift. The fit already corrected this period, this only keeps the next one centred.
        let drift = -Double(fit.slope) * Double(P) / (2 * .pi)
        if abs(drift) > 0.5 { lockDelay += drift }

        if full {
            let r = grid(steady - mean)
            powers.append(Array(vDSP.add(multiplication: (r.re, r.re), multiplication: (r.im, r.im))[lo..<hi]))
            // How long ago the sweep's middle came straight from the speaker.
            let middle = lockDelay + spec.sweepSamples / 2
            var ago = (Double(frameIndex % 2 == 0 ? P : H) - middle).truncatingRemainder(dividingBy: Double(P))
            if ago < 0 { ago += Double(P) }
            heard.append(time - ago / spec.sampleRate)
            if powers.count > Self.smoothing { powers.removeFirst(); heard.removeFirst() }
        }
        ring.append((half, steady))
        if ring.count > Self.backgroundFrames { ring.removeFirst() }
        guard powers.count == Self.smoothing else {
            return emit(time, calibrating ? .calibrating(progress) : .settling)
        }
        let p = vDSP.divide(powers.dropFirst().reduce(powers[0]) { vDSP.add($0, $1) }, Float(Self.smoothing))
        tracker.velocityCoupling = spec.dopplerRangeCoupling - (time - heard.reduce(0, +) / Double(heard.count))
        let level = fit.gain * fit.reference
        if calibrating { return calibrate(p, level, time) }
        followLoudness(p, level)
        return detect(p, time)
    }

    /// Echo spectrum over the chirp band, or a profile on the range grid.
    private struct Band {
        var re: [Float], im: [Float]
        init(_ n: Int) { re = [Float](repeating: 0, count: n); im = re }
        init(re: [Float], im: [Float]) { self.re = re; self.im = im }
        static func - (a: Band, b: Band) -> Band { Band(re: vDSP.subtract(a.re, b.re), im: vDSP.subtract(a.im, b.im)) }
    }

    /// Level, phase and delay of this period's direct path relative to the reference.
    private struct Fit {
        var gain: Float, phase: Float, slope: Float, likeness: Float, reference: Float
        /// Direct path becomes amplitude 1, phase 0, delay 0.
        func apply(_ b: Band) -> Band { rotate(b, sign: -1, scale: 1 / (gain * reference)) }
        func undo(_ b: Band) -> Band { rotate(b, sign: 1, scale: gain * reference) }
        private func rotate(_ b: Band, sign: Float, scale: Float) -> Band {
            var out = b
            for i in b.re.indices {
                let a = sign * (phase + slope * Float(i)), c = cos(a) * scale, s = sin(a) * scale
                out.re[i] = b.re[i] * c - b.im[i] * s; out.im[i] = b.re[i] * s + b.im[i] * c
            }
            return out
        }
    }

    private func grid(_ b: Band) -> Band {
        let pad = [Float](repeating: 0, count: G - M)
        let t = inverse.transform(real: b.re + pad, imaginary: b.im + pad)
        return Band(re: t.real, im: t.imaginary)
    }

    private func align(_ h: Band, setReference amplitude: Float) -> Fit {
        var dr = [Float](), di = [Float]()
        let gateCount = Self.gate.count
        for k in 0..<Self.probes {
            var re: Float = 0, im: Float = 0
            for (n, g) in Self.gate.enumerated() {
                let a = h.re[(g + G) % G], b = h.im[(g + G) % G]
                let c = probeCos[k * gateCount + n], s = probeSin[k * gateCount + n]
                re += a * c - b * s; im += a * s + b * c
            }
            dr.append(re); di.append(im)
        }
        if refR.isEmpty { refR = dr; refI = di; refAmplitude = amplitude.squareRoot() }
        let energy = vDSP.sumOfSquares(dr) + vDSP.sumOfSquares(di)
        let refEnergy = vDSP.sumOfSquares(refR) + vDSP.sumOfSquares(refI)
        var cr = [Float](), ci = [Float]()
        for k in 0..<Self.probes {
            cr.append(dr[k] * refR[k] + di[k] * refI[k]); ci.append(di[k] * refR[k] - dr[k] * refI[k])
        }
        let half = Self.probes / 2
        var sr: Float = 0, si: Float = 0
        for k in 0..<half {
            sr += cr[k + half] * cr[k] + ci[k + half] * ci[k]; si += ci[k + half] * cr[k] - cr[k + half] * ci[k]
        }
        let slope = atan2(si, sr) / (probeBins[half] - probeBins[0]) // radians per band bin
        var ar: Float = 0, ai: Float = 0
        for k in 0..<Self.probes {
            let a = -slope * probeBins[k], c = cos(a), s = sin(a)
            ar += cr[k] * c - ci[k] * s; ai += cr[k] * s + ci[k] * c
        }
        let size = hypot(ar, ai)
        return Fit(gain: size / refEnergy, phase: atan2(ai, ar), slope: slope,
                   likeness: size / (energy * refEnergy).squareRoot(), reference: refAmplitude)
    }

    /// The part of a residual that is short in time. An echo of the sweep fills its share of the period evenly, so
    /// the level half of that share exceeds sits near its peak; a click towers over it.
    /// Loud clicks leave traces after cutting, so the caller drops that period altogether.
    private func clickPart(of residual: Band) -> (part: Band, loud: Bool)? {
        var raw = residual
        for i in 0..<M {
            raw.re[i] = residual.re[i] * ur[i] - residual.im[i] * ui[i]
            raw.im[i] = residual.re[i] * ui[i] + residual.im[i] * ur[i]
        }
        let t = grid(raw)
        let power = vDSP.add(multiplication: (t.re, t.re), multiplication: (t.im, t.im))
        let level = quantile(power, 1 - ChirpSpec.sweepShare / 2), highest = vDSP.maximum(power)
        guard level > 0, highest > 12 * level else { return nil }
        var mask = [Float](repeating: 0, count: G)
        for i in 0..<G where power[i] > 12 * level {
            for k in -6...6 { mask[(i + k + G) % G] = 1 }
            // and its decay, down to the surrounding level
            for direction in [-1, 1] {
                var k = 6
                while k < G / 4, power[(i + direction * k + G) % G] > 2 * level {
                    mask[(i + direction * k + G) % G] = 1; k += 1
                }
            }
        }
        let f = gridForward.transform(real: vDSP.multiply(t.re, mask), imaginary: vDSP.multiply(t.im, mask))
        var out = Band(M)
        for i in 0..<M {
            let a = f.real[i] / Float(G), b = f.imaginary[i] / Float(G)
            out.re[i] = a * ur[i] + b * ui[i]; out.im[i] = b * ur[i] - a * ui[i]
        }
        return (out, highest > 60 * level)
    }

    private var progress: Double {
        min(Double(calibrationFrames) * spec.frameDuration / settings.calibrationSeconds, 1)
    }

    /// A dropped period: say nothing new, let the track coast.
    private func hold(_ time: Double) -> SonarReading? {
        if calibrating { return emit(time, .calibrating(progress)) }
        tracker.update(time: time, measured: nil)
        return emit(time, ring.count >= Self.backgroundFrames ? .measuring : .settling)
    }

    private func blind(_ time: Double, _ status: SonarStatus) -> SonarReading? {
        tracker.reset(); heldProfile.removeAll()
        return emit(time, status)
    }

    // MARK: calibration

    /// Per-cell median over the last few seconds. A median survives somebody walking through; what does not
    /// survive is a cell they stood in, so bursts are counted and calibration is extended until it is calm.
    private func calibrate(_ p: [Float], _ level: Float, _ time: Double) -> SonarReading? {
        calibration.append(p); calibrationLevels.append(level); calibrationFrames += 1
        let need = Int(settings.calibrationSeconds / spec.frameDuration)
        if calibration.count > need { calibration.removeFirst(); calibrationLevels.removeFirst() }
        guard calibration.count == need, calibrationFrames % 10 == 0 else { return emit(time, .calibrating(progress)) }

        let count = p.count
        var medians = [Float](repeating: 0, count: count), bursts = 0
        for r in 0..<count {
            var column = calibration.map { $0[r] }
            column.sort()
            medians[r] = max(column[need / 2], .leastNormalMagnitude)
            if column[need - 1] > 10 * medians[r] { bursts += 1 }
        }
        // A quiet level learned at two loudnesses fits neither. Wait until the last seconds all had the same one.
        let usual = quantile(calibrationLevels, 0.5)
        let odd = calibrationLevels.filter { max($0 / usual, usual / $0) > Self.levelStep }.count
        let calm = bursts * 50 < count /* under 2 % of the distances */ && odd * 10 < need
        guard calm || calibrationFrames >= need * 3 else { return emit(time, .calibrating(0.95)) }

        floor = (0..<count).map { r in
            let a = max(0, r - 4), b = min(count, r + 5)
            return max(medians[r], vDSP.mean(medians[a..<b]))
        }
        if !calm {
            // Keep a disturbed cell from being learned as normal and staying blind.
            let limit = 10 * quantile(floor, 0.25)
            floor = floor.map { min($0, limit) }
        }
        floorLevel = usual; calibratedLevel = usual
        let peaks = calibration.map { vDSP.maximum(contrast($0).0) }.sorted()
        quietPeak = max(peaks[need / 2], 1.5)
        // 10 dB is far outside receiver noise; the margin over the loudest quiet frame covers curtains and fans.
        threshold = calm ? min(max(10, 1.6 * peaks[need - 1]), 60) : 16
        quality = calm ? 1 : 0.4
        disturbed = !calm
        calibrating = false; calibration.removeAll(); calibrationLevels.removeAll()
        tracker.reset()
        return emit(time, .measuring)
    }

    // MARK: detection

    /// Everything is measured relative to the direct path, so a louder chirp shrinks the noise and a quieter one lifts
    /// it. When the loudness changed for good, move the noise part of the quiet level along; echoes that grow with the
    /// chirp (a curtain) keep theirs. Without this a chirp turned up after calibration would see no farther than before.
    private func followLoudness(_ p: [Float], _ level: Float) {
        recent.append((level, quantile(p, 0.3)))
        if recent.count > Self.levelFrames { recent.removeFirst() }
        guard recent.count == Self.levelFrames else { return }
        let levels = recent.map(\.level).sorted(), now = levels[Self.levelFrames / 2]
        guard levels[Self.levelFrames - 1] / levels[0] < Self.levelStep, max(now / floorLevel, floorLevel / now) > Self.levelStep else { return }
        // Noise that does not come from the chirp goes with the square of the loudness; what the microphone hears now
        // decides how much of that really happened. Anything beyond it is new noise and must keep costing confidence.
        let expected = (floorLevel / now) * (floorLevel / now)
        let old = quantile(floor, 0.3)
        let measured = quantile(recent.suffix(25).map(\.noise), 0.5) / old
        let scale = min(max(measured, min(expected, 1)), max(expected, 1))
        // Up to 2 dB over the plain noise is only the spread of the estimate.
        floor = floor.map { value in
            let echo = max(value - 1.6 * old, 0)
            return (value - echo) * scale + echo
        }
        floorLevel = now
        recent.removeAll()
    }

    /// Residual power over the quiet level, divided by how much this period's noise rose. The noise is an ordered
    /// statistic taken both locally and over the whole profile: a click covers only the half period it falls in,
    /// so the local one catches it; a body with a long tail of reflections spoils the local one only mildly.
    private func contrast(_ p: [Float]) -> ([Float], Float) {
        let ratio = vDSP.divide(p, floor)
        let n = ratio.count
        let overall = quantile(stride(from: 0, to: n, by: 3).map { ratio[$0] }, 0.3)
        let reach = Int(1.2 / spec.metresPerBin), guardBins = Int(0.25 / spec.metresPerBin)
        var out = [Float](repeating: 0, count: n)
        let block = 8
        for start in stride(from: 0, to: n, by: block) {
            let centre = min(start + block / 2, n - 1)
            var cells = [Float]()
            for r in stride(from: centre - reach, through: centre + reach, by: 6)
                where r >= 0 && r < n && abs(r - centre) > guardBins { cells.append(ratio[r]) }
            let noise = max(1, overall, quantile(cells, 0.35))
            for r in start..<min(start + block, n) { out[r] = ratio[r] / noise }
        }
        return (out, max(1, overall))
    }

    private func detect(_ p: [Float], _ time: Double) -> SonarReading? {
        let (s, rise) = contrast(p)
        var best = Int(vDSP.indexOfMaximum(s).0)
        let strongest = s[best]
        // Stay with the echo already followed unless another one is clearly stronger.
        if let expected = tracker.predicted(at: time) {
            let centre = Int(expected / spec.metresPerBin) - lo
            let w = Int(tracker.gate(at: time) / spec.metresPerBin)
            let a = max(0, centre - w), b = min(s.count, centre + w + 1)
            if a < b, let near = (a..<b).max(by: { s[$0] < s[$1] }), s[near] >= threshold, s[near] * 6 > strongest {
                best = near
            }
        }
        var measured: Double?
        if s[best] >= threshold {
            var sum: Float = 0, moment: Float = 0
            for r in max(0, best - 12)...min(s.count - 1, best + 12) where s[r] > s[best] / 4 {
                sum += s[r]; moment += s[r] * Float(r)
            }
            measured = (Double(moment / sum) + Double(lo)) * spec.metresPerBin
        }
        tracker.update(time: time, measured: measured)

        if !tracker.alive {
            // Follow slow changes of the room's own noise, about 0.2 dB per second.
            for r in 0..<floor.count { floor[r] *= p[r] > floor[r] ? 1.002 : 0.998 }
        }
        heldProfile = heldProfile.isEmpty ? s : vDSP.maximum(heldProfile, s)
        heldPeak = max(heldPeak, strongest); heldRise = rise
        return emit(time, .measuring)
    }

    // MARK: reach

    /// How far away a walking person would still be found with the present noise and loudness: the echo falls with the square
    /// of the distance. A noisy strip (a curtain) does not end the reach, half a metre without a chance does.
    private func updateReach() {
        let gap = Int(0.5 / spec.metresPerBin)
        var last = -1
        for i in 0..<floor.count {
            let r = Float(Double(i + lo) * spec.metresPerBin), echo = Float(Self.personEcho) / (r * r)
            if echo * echo >= Self.reachMargin * threshold * floor[i] * heldRise { last = i } else if i - last > gap { break }
        }
        let new = last < 0 ? 0 : Double(last + 1 + lo) * spec.metresPerBin
        let smooth = reach.map { $0 + 0.1 * (new - $0) } ?? new
        reach = smooth
        if let shown = shownReach, smooth > shown - 0.25, smooth < shown + 0.65 { return }
        shownReach = smooth < settings.minRange + 0.05 ? 0 : max(((smooth + 0.05) * 2).rounded(.down) / 2, 0.5)
    }

    // MARK: output

    private func emit(_ time: Double, _ status: SonarStatus) -> SonarReading? {
        guard frameIndex % Self.publishEvery == 0 else { return nil }
        defer { heldProfile.removeAll(); heldPeak = 0 }
        guard status == .measuring else {
            return SonarReading(time: time, status: status, calibrationDisturbed: disturbed && !calibrating)
        }
        if !heldProfile.isEmpty || shownReach == nil { updateReach() }
        let thresholdDB = db(threshold), quiet = db(quietPeak), now = db(max(heldPeak, 1)), riseDB = db(heldRise)
        let target = tracker.target
        let motion = target != nil
            ? 0.5 + 0.5 * min(max((now - thresholdDB) / 25, 0), 1)
            : 0.49 * min(max((now - quiet) / (thresholdDB - quiet), 0), 1)
        var rows = [Float]()
        if !heldProfile.isEmpty {
            let n = heldProfile.count
            rows = (0..<settings.rows).map { r in
                let a = r * n / settings.rows, b = max(a + 1, (r + 1) * n / settings.rows)
                return Float(db(max(vDSP.maximum(heldProfile[a..<b]), 1e-3)))
            }
        }
        // An echo that stays in one place may be a curtain nobody could hear at calibration. Interference makes such an
        // echo wander by up to 0.7 m, so its speed proves nothing; a metre of way does.
        let doubtful = isLouder && target != nil && tracker.span < 1
        return SonarReading(time: time, status: .measuring, target: target, motion: motion,
                            confidence: quality * min(max(1 - (riseDB - 3) / 20, 0.1), doubtful ? 0.5 : 1),
                            profile: rows, thresholdDB: thresholdDB, noiseRiseDB: riseDB,
                            calibrationDisturbed: disturbed, louderThanCalibrated: isLouder, reach: shownReach)
    }

    // MARK: helpers

    private func db(_ v: Float) -> Double { 10 * log10(Double(v)) }
    private func push(_ history: inout [Bool], _ v: Bool) {
        history.append(v)
        if history.count > 25 { history.removeFirst() }
    }
    private func circular(_ a: Int, _ b: Int) -> Int { let d = abs(a - b); return min(d, G - d) }
    private func quantile(_ v: [Float], _ q: Double) -> Float {
        guard !v.isEmpty else { return 1 }
        return v.sorted()[min(Int(Double(v.count) * q), v.count - 1)]
    }
}
