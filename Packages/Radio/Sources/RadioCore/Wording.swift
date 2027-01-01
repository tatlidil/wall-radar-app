import Foundation
import RadarKit

/// What the user can do when radio does not measure.
public enum RadioRemedy: String, Sendable, CaseIterable {
    case chooseDevices, learnAgain
    public var title: String {
        switch self { case .chooseDevices: L("Cihaz seç", "Choose devices"); case .learnAgain: L("Yeniden dene", "Try again") }
    }
}

/// Text for a reading. Kept here so tests can check what the app claims.
public enum RadioWording {
    public static var noDevice: String { L("Cihaz seçilmemiş. Önce evinde duran bir Bluetooth cihazı seç.", "No device chosen. First choose a Bluetooth device that stays in your home.") }

    /// Text of `Evidence.detail`. Names the path between phone and device, never a position.
    public static func detail(_ r: RadioReading, book: RadioBook) -> String {
        let links = L("\(r.linksUsed) bağlantı izleniyor", "watching \(Words.count(r.linksUsed, "link"))")
        guard r.detected else {
            return r.changed == nil ? L("Sakin, \(links)", "Quiet, \(links)")
                : L("Sinyal düzeyi değişti, şu an dalgalanma yok, \(links)", "Signal level changed, steady right now, \(links)")
        }
        guard let e = book.emitter(r.strongest) else { return L("Sinyallerde hareket, \(links)", "Movement in the signals, \(links)") }
        let place = book.room(e.roomID).map { " (\($0.name))" } ?? ""
        return L("Telefon ile \(e.title)\(place) arasındaki yolun yakınında hareket, \(links)", "Movement near the path between the phone and \(e.title)\(place), \(links)")
    }

    /// Why nothing is measured in this phase; nil while measuring or learning.
    public static func pause(_ p: RadioPhase) -> String? {
        switch p {
        case .noEmitters: noDevice
        case .phoneMoving: L("Telefon hareket ediyor. Bir yere bırak.", "The phone is moving. Put it down.")
        case .phoneUnknown: L("Telefonun durup durmadığı anlaşılamıyor, bu yüzden ölçüm yok.", "Cannot tell whether the phone lies still, so nothing is measured.")
        case .settling: L("Telefonun durması bekleniyor", "Waiting for the phone to lie still")
        case .verifying: L("Önceki sessiz kayıt hâlâ uyuyor mu, bakılıyor", "Checking whether the earlier quiet recording still fits")
        case .noSignal: L("Seçtiğin cihazlardan sinyal gelmiyor. Açık ve yakında mı?", "No signal from the devices you chose. Are they on and nearby?")
        case .interference: L("Kablosuz trafik yoğun, şu an ölçemiyor", "Too much wireless traffic to measure right now")
        case .cannotLearn(.sparse): L("Seçtiğin cihazlar çok seyrek yayın yapıyor. Beklemek yetmez, başka cihaz seç.",
                                     "The devices you chose send too rarely. Waiting will not help, choose another one.")
        case .cannotLearn(.unstable): L("Sinyal bir dakika boyunca sabit kalmadı. Telefonun yerini değiştir ya da başka cihaz seç. Bu arada denemeye devam ediyor.",
                                       "The signal did not stay steady for a minute. Move the phone or choose another device. It keeps trying meanwhile.")
        case .nothingUsable: L("Şu an kullanılabilen cihaz kalmadı. Yeniden dene ya da başka cihaz seç.", "None of your devices can be used right now. Try again or choose another one.")
        case .calibrating, .running: nil
        }
    }

    /// The next step in this phase, most useful first. Empty when waiting is all there is to do.
    public static func remedies(_ p: RadioPhase) -> [RadioRemedy] {
        switch p {
        case .noEmitters, .noSignal, .cannotLearn(.sparse): [.chooseDevices]
        case .cannotLearn(.unstable), .nothingUsable: [.learnAgain, .chooseDevices]
        default: []
        }
    }

    public static func status(_ l: LinkReading, now: TimeInterval) -> String { status(RadioRow(l, now: now)) }

    public static func status(_ r: RadioRow) -> String {
        switch r.status {
        case .learning: L("Öğreniliyor", "Learning")
        case .active where !r.isMeasured: L("Şu an ölçülmüyor", "Not measured right now")
        case .active: r.isMoving ? L("Dalgalanıyor", "Fluctuating") : r.levelChanged ? L("Düzeyi değişti, şu an sabit", "Level changed, steady now") : L("Sakin", "Quiet")
        case .thin: L("Az sinyal geldi, şu an sayılmıyor", "Too few signals, not counted right now")
        case .missing: r.silence.map { L("\(Words.duration($0)) boyunca duyulmadı", "Not heard for \(Words.duration($0))") } ?? L("Duyulmuyor", "Not heard")
        case .notHeard: L("Duyulmadı. Cihaz açık mı?", "Not heard. Is the device on?")
        case .sparse: L("Çok seyrek yayın yapıyor, kullanılmıyor", "Sends too rarely, not used")
        case .unstable: L("Ölçüm sırasında sabit kalmadı, kullanılmıyor", "Not steady while learning, not used")
        case .checking: L("Yeni kimlikle döndü, eski kaydına uyuyor mu bakılıyor", "Back under a new identifier, checking it against its old recording")
        case .shifted: L("Düzeyi değişti. Cihaz ya da eşya taşındıysa yeniden ölç", "Level changed. If the device or furniture was moved, learn again")
        }
    }

    public static func note(_ n: RadioCandidate.Note?) -> String? {
        switch n {
        case nil: nil
        case .weak: L("Zayıf, komşunun olabilir", "Weak, may belong to a neighbour")
        case .sparse: L("Seyrek yayın yapıyor", "Sends rarely")
        case .rotating: L("Kimliği değişiyor", "Changes its identifier")
        case .portable: L("Taşınan bir cihaz gibi görünüyor", "Looks like something people carry")
        }
    }

    /// Asked before a doubtful device is taken.
    public static func warning(_ c: RadioCandidate) -> String {
        switch c.note {
        case .rotating: L("\(c.name) zaman zaman kimliğini değiştiriyor. Adından tanınmaya çalışılır, ama ölçüm ara ara kesilir ve bazen sana sorulur.",
                          "\(c.name) changes its identifier from time to time. It is followed by its name, but measuring stops now and then and you may be asked.")
        default: L("\(c.name) çok seyrek yayın yapıyor. Tek başına büyük olasılıkla ölçüme yetmez.",
                   "\(c.name) sends very rarely. On its own it will most likely not be enough to measure.")
        }
    }

    public static func question(_ e: RadioEmitter) -> String {
        L("\(e.title) duyulmuyor, ama aynı adla yayın yapan yeni bir cihaz var. Bu yine \(e.title) mi?",
          "\(e.title) is not heard, but there is a new device with the same name. Is this still \(e.title)?")
    }
}
