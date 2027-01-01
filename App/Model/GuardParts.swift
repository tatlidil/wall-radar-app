import Foundation
import RadarKit

// The parts of guard mode that need neither a phone nor a clock of their own.

/// Finds the stretches in which no alert was possible: the samples stopped, a sensor went blind, or iOS had stopped the app.
struct GapFinder {
    struct Gap: Identifiable, Equatable {
        var id = UUID()
        /// Calendar time.
        var start: TimeInterval
        var end: TimeInterval
        var length: TimeInterval
    }
    /// Shorter ones are only counted in the total of the run.
    static let shortest: TimeInterval = 10

    private var last: (now: TimeInterval, uptime: TimeInterval)?
    private var open: (now: TimeInterval, uptime: TimeInterval)?

    /// Call with every reading. Lengths come from `uptime`, because the calendar time may be set back.
    /// - Parameters:
    ///   - counts: guard mode should be listening now.
    ///   - longestPause: more than this between two calls and the app itself had been stopped.
    /// - Returns: a gap that has just ended.
    mutating func update(now: TimeInterval, uptime: TimeInterval, counts: Bool, isListening: Bool, longestPause: TimeInterval) -> Gap? {
        defer { last = (now, uptime) }
        guard counts else { open = nil; return nil }
        if let last, uptime - last.uptime > longestPause { open = open ?? last }
        if !isListening { open = open ?? (now, uptime); return nil }
        return close(now, uptime)
    }

    /// The gap that is still open when guard mode ends.
    mutating func finish(now: TimeInterval, uptime: TimeInterval) -> Gap? {
        defer { self = GapFinder() }
        if let last, open == nil, uptime - last.uptime > Self.shortest { open = last }
        return close(now, uptime)
    }

    private mutating func close(_ now: TimeInterval, _ uptime: TimeInterval) -> Gap? {
        defer { open = nil }
        guard let open, uptime - open.uptime >= Self.shortest else { return nil }
        return Gap(start: open.now, end: max(now, open.now), length: uptime - open.uptime)
    }
}

/// Decides when a cat or a dog has called often enough to be worth a message.
struct PetCalls {
    /// Results closer together than this are one and the same bark.
    static let apart: TimeInterval = 2
    static let needed = 3
    static let within: TimeInterval = 60
    static let cooldown: TimeInterval = 600

    private var heard: [Subject: [TimeInterval]] = [:]
    private var told: [Subject: TimeInterval] = [:]
    /// The last result of each, also of a call that goes on.
    private var latest: [Subject: TimeInterval] = [:]

    /// True when this sound makes the message due.
    mutating func hear(_ subject: Subject, uptime: TimeInterval) -> Bool {
        var times = heard[subject, default: []].filter { uptime - $0 <= Self.within }
        defer { latest[subject] = uptime }
        if let last = latest[subject], uptime - last < Self.apart { return false }
        times.append(uptime)
        heard[subject] = times
        guard times.count >= Self.needed, told[subject].map({ uptime - $0 >= Self.cooldown }) ?? true else { return false }
        told[subject] = uptime; heard[subject] = []
        return true
    }
}

/// What the setup screen has to say before guard mode starts.
struct GuardReadiness: Equatable {
    struct Note: Equatable, Identifiable {
        enum Weight { case blocks, warns, tells }
        var text: Phrase
        var weight: Weight = .warns
        /// Can be changed in the Settings of this app.
        var opensSettings = false
        var id: String { text.english }
    }

    var onCharger = true
    /// Why the wall sensor cannot work at all, and whether a permission would change that.
    var wallProblem: Phrase?
    var wallNeedsPermission = false
    /// The last wall check was passed. nil: there was none.
    var isWallTested: Bool?
    var isMicrophoneDenied = false
    var hasRadioDevices = false
    var isBluetoothDenied = false
    /// nil: not asked yet.
    var areNotificationsAllowed: Bool?
    var loud = false
    var hints = false
    /// 0...1, as iOS reports it for whatever plays now.
    var volume: Float = 1
    /// Name of a connected headphone or speaker.
    var otherOutput: String?
    var logProblem: Phrase?

    /// Radio alone never gets past "Emin değilim", so it can alert only when hints count too.
    var canStartWithoutWall: Bool { hints && hasRadioDevices && !isBluetoothDenied }
    var isBlocked: Bool { wallProblem != nil && !canStartWithoutWall }

    var notes: [Note] {
        var out: [Note] = []
        if let wallProblem {
            out.append(Note(text: wallProblem, weight: .blocks, opensSettings: wallNeedsPermission))
        } else if isWallTested != true {
            out.append(Note(text: Phrase("Başarılı bir duvar testi yok. Adımların bu duvardan duyulup duyulmadığı bilinmiyor.",
                                         "No wall check has been passed. It is not known whether steps can be heard through this wall.")))
        }
        if isMicrophoneDenied {
            out.append(Note(text: Phrase("Mikrofon izni kapalı. Telefon kilitlenince dinleme durur ve sesler duyulmaz.",
                                         "Microphone access is off. Guarding stops when the phone locks, and sounds are not heard."), opensSettings: true))
        }
        if !onCharger {
            out.append(Note(text: Phrase("Telefon şarjda değil. Pil bitince dinleme durur.", "The phone is not charging. Guarding stops when the battery is empty.")))
        }
        if let logProblem { out.append(Note(text: logProblem)) }
        if areNotificationsAllowed == false {
            out.append(Note(text: Phrase("Bildirim izni kapalı. Uyarı yalnız ekranda ve günlükte görünür.",
                                         "Notifications are off. Alerts show only on the screen and in the log."), opensSettings: true))
        }
        if hasRadioDevices, isBluetoothDenied {
            out.append(Note(text: Phrase("Bluetooth izni kapalı. Radyo dinleyemez.", "Bluetooth access is off. Radio cannot listen."), opensSettings: true))
        }
        if !loud {
            out.append(Note(text: Phrase("Sessiz modda ya da Odak açıkken uyarı ses çıkarmaz. Ses istiyorsan “Yüksek sesle uyar”ı aç.",
                                         "In silent mode or with a Focus on, alerts make no sound. Turn on “Alert loudly” if you want sound."), weight: .tells))
        } else if let otherOutput {
            out.append(Note(text: Phrase("\(otherOutput) bağlı. Siren telefondan çalmalı; “Sireni dene” ile dinle.",
                                         "\(otherOutput) is connected. The siren should play from the phone; use “Try the siren” to make sure."), weight: .tells))
        } else if volume < 0.6 {
            out.append(Note(text: Phrase { L("Ses kısık görünüyor (\(Words.percent(Double(volume)))). Sireni denerken ses tuşuyla aç.",
                                             "The volume looks low (\(Words.percent(Double(volume)))). Turn it up with the buttons while you try the siren.") }))
        }
        out.append(Note(text: Phrase("Titreşimi kapat ya da uçak modunu aç. Gelen arama ve mesajlar telefonu titretir, bu hareket sanılabilir.",
                                     "Turn vibration off or use airplane mode. Calls and messages shake the phone, and that can look like movement."), weight: .tells))
        return out
    }
}
