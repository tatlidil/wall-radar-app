import Foundation

public enum Acoustics {
    /// Speed of sound at about 20 °C. A 10 °C error shifts distances by under 2 %.
    public static let speedOfSound = 343.0
}

/// The transmitted signal: one windowed linear up-chirp per period, repeated without a gap.
///
/// Why these numbers:
/// - 17 to 19 kHz: most adults no longer hear it, and phone speakers still radiate it. The iPhone 8 weakens clearly above
///   19 kHz (arXiv 2012.04770), and what the speaker swallows is missing from the reach. The iPhone 12 Pro was not measured.
///   Cats hear to about 85 kHz and dogs to about 45 kHz (Heffner), so for them this is an ordinary audible sound.
/// - 2 kHz of bandwidth gives c / 2B = 9 cm between separable echoes. A body is larger than that, so in the simulator it is found
///   a little farther away than with 3.5 kHz: its parts add up instead of being told apart.
/// - An 80 ms period puts the wrap-around at 13.7 m. An echo from farther away folds back to a short distance, so the
///   period must be much longer than the 6 m on screen needs: at 40 ms somebody at 8.5 m showed up at 1.6 m.
///   Echoes between 6 and 13.7 m land at their true distance and are left out.
/// - The sweep lasts `sweepShare` of the period. A longer sweep carries more energy but smears moving echoes more
///   (see `dopplerRangeCoupling`).
public struct ChirpSpec: Sendable, Equatable {
    public let sampleRate: Double
    /// Samples from one chirp to the next. Always a length vDSP can transform directly, so matched filtering is an exact
    /// circular correlation over one period.
    public let period: Int
    public let sweepSamples: Double
    static let sweepShare = 0.375
    public let f0: Double
    public let f1: Double
    /// Complex range bins per period, and audio samples per range bin.
    public let gridCount: Int
    public let gridStride: Int
    /// First DFT bin and number of DFT bins used.
    public let firstBin: Int
    public let binCount: Int

    /// Returns nil when the sample rate cannot carry the band.
    public init?(sampleRate: Double, f0: Double = 17_000, f1: Double = 19_000, periodSeconds: Double = 0.080) {
        guard sampleRate >= 44_000, sampleRate <= 200_000, f1 > f0, f1 < sampleRate * 0.48 else { return nil }
        let target = sampleRate * periodSeconds
        let lengths = [1, 3, 5, 15].flatMap { f in (6...14).map { f << $0 } }.sorted()
        guard let p = lengths.first(where: { Double($0) >= target * 0.9 }) else { return nil }
        self.sampleRate = sampleRate; self.f0 = f0; self.f1 = f1
        period = p
        sweepSamples = Double(p) * Self.sweepShare
        gridStride = sampleRate > 70_000 ? 8 : 4
        gridCount = p / gridStride
        firstBin = Int((f0 / sampleRate * Double(p)).rounded())
        binCount = Int((f1 / sampleRate * Double(p)).rounded()) - firstBin + 1
        guard binCount <= gridCount else { return nil }
    }

    /// Samples between two evaluations. Each looks at one whole period, so neighbours share half their samples.
    public var hop: Int { period / 2 }
    public var frameDuration: Double { Double(hop) / sampleRate }
    /// Metres of one-way distance per range bin.
    public var metresPerBin: Double { Acoustics.speedOfSound * Double(gridStride) / sampleRate / 2 }
    public var unambiguousRange: Double { metresPerBin * Double(gridCount) }
    public var centreFrequency: Double { (f0 + f1) / 2 }
    /// Seconds. For an up-chirp an echo receding at v (m/s) appears v * this too far, because the Doppler shift
    /// looks like extra delay. The tracker's measurement model takes this out.
    public var dopplerRangeCoupling: Double { centreFrequency * (sweepSamples / sampleRate) / (f1 - f0) }

    /// The signal at any fractional sample position, peak 1. Periodic.
    public func value(at position: Double) -> Double {
        var u = position.truncatingRemainder(dividingBy: Double(period))
        if u < 0 { u += Double(period) }
        guard u < sweepSamples else { return 0 }
        // Tukey window, half of it flat. Soft edges keep the 12.5 Hz repetition from clicking audibly.
        let x = u / sweepSamples, taper = 0.25
        let edge = min(x, 1 - x)
        let w = edge >= taper ? 1 : 0.5 - 0.5 * cos(.pi * edge / taper)
        let t = u / sampleRate
        let rate = (f1 - f0) / (sweepSamples / sampleRate)
        return w * sin(2 * .pi * (f0 * t + 0.5 * rate * t * t))
    }

    public var waveform: [Float] { (0..<period).map { Float(value(at: Double($0))) } }
}
