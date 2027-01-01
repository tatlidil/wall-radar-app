import AVFoundation
import RadarKit

/// Two alternating tones, made in memory. Plays from the phone's own speaker, even when the ring switch is on silent.
/// Everything happens on its own queue, because taking the audio session can block for a moment.
final class Siren: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    static let length = 30

    private let queue = DispatchQueue(label: "guard.siren", qos: .userInitiated)
    // queue
    private var player: AVAudioPlayer?
    private var ended: (@Sendable (Bool) -> Void)?
    private var observers: [NSObjectProtocol] = []

    /// `ended` comes once per call, on main: with true after the last tone or after `stop()`; with false when it could not play, was
    /// cut off by a call, or does not come out of the phone's own speaker. Then nobody can be sure that it was heard.
    func play(seconds: Int = Siren.length, ended: @escaping @MainActor (Bool) -> Void) {
        queue.async { [self] in
            finish()
            self.ended = { played in DispatchQueue.main.async { MainActor.assumeIsolated { ended(played) } } }
            let p: AVAudioPlayer
            do {
                try AudioDesk.shared.take(.siren)
                p = try AVAudioPlayer(data: Self.wave)
                p.delegate = self; p.volume = 1; p.numberOfLoops = seconds - 1
                guard p.play() else { finish(played: false); return }
                player = p
            } catch { finish(played: false); return }
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
                guard note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
                self?.fail()
            })
            // Headphones may take the sound away in the middle.
            observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.queue.async { if let p = self.player { self.checkSpeaker(p) } }
            })
            checkSpeaker(p)
            // A player that hangs says nothing.
            for wait in [1, Double(seconds) + 2] {
                queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                    guard let self, self.player === p, wait > 1 || !p.isPlaying else { return }
                    self.finish(played: false)
                }
            }
        }
    }
    private func fail() { queue.async { self.finish(played: false) } }

    /// A route settles within a moment, so it gets three looks.
    private func checkSpeaker(_ p: AVAudioPlayer, looks: Int = 3) {
        guard player === p, !AudioDesk.shared.forceSpeaker() else { return }
        guard looks > 1 else { finish(played: false); return }
        queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.checkSpeaker(p, looks: looks - 1) }
    }

    func stop() { queue.async { self.finish() } }

    private func finish(played: Bool = true) {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        player?.stop(); player = nil
        guard let done = ended else { return }
        ended = nil
        AudioDesk.shared.leave(.siren)
        done(played)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        queue.async { if self.player === player { self.finish(played: flag) } }
    }

    /// One second, 16-bit mono WAV: half a second at 880 Hz, half at 1174 Hz. Both complete whole cycles.
    static let wave: Data = {
        let rate = 44_100, n = rate
        var d = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + n * 2)); d.append(contentsOf: Array("WAVEfmt ".utf8))
        put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
        d.append(contentsOf: Array("data".utf8)); put(UInt32(n * 2))
        for i in 0..<n {
            let t = Double(i) / Double(rate), f = t < 0.5 ? 880.0 : 1174.0
            put(Int16(0.8 * 32_767 * sin(2 * .pi * f * t)))
        }
        return d
    }()
}
