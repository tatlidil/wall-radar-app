import AVFoundation
import CoreBluetooth
import CoreMotion
import UserNotifications
import RadarKit

/// What iOS asks the user for. Reading a status never raises a question.
enum Permission: String, CaseIterable, Identifiable {
    case motion, microphone, bluetooth, camera, localNetwork, notifications
    enum Status {
        case allowed, denied, notAsked
        /// iOS does not tell apps.
        case unknown
        var title: String {
            switch self {
            case .allowed: L("Açık", "On")
            case .denied: L("Kapalı", "Off")
            case .notAsked: L("Henüz sorulmadı", "Not asked yet")
            case .unknown: L("Gerekince sorulur", "Asked when needed")
            }
        }
    }
    var id: String { rawValue }

    var title: String {
        switch self {
        case .motion: L("Hareket", "Motion")
        case .microphone: L("Mikrofon", "Microphone")
        case .bluetooth: "Bluetooth"
        case .camera: L("Kamera", "Camera")
        case .localNetwork: L("Yerel ağ", "Local network")
        case .notifications: L("Bildirimler", "Notifications")
        }
    }
    var use: String {
        switch self {
        case .motion: L("Duvardaki titreşim için. Onsuz duvar dinlenemez.", "For vibration in the wall. Without it the wall cannot be measured.")
        case .microphone: L("Miyavlama, havlama ve adım sesi için. Kaydedilmez.", "For meows, barks and step sounds. Never recorded.")
        case .bluetooth: L("Radyo için.", "For Radio.")
        case .camera: L("Röntgen ve İkinci telefon için.", "For X-ray and Second phone.")
        case .localNetwork: L("İki telefonun birbirini bulması için.", "So that two phones find each other.")
        case .notifications: L("Evi dinlerken uyarmak için.", "For alerts while guarding the home.")
        }
    }

    /// `.notifications` answers later: see `notificationStatus()`.
    var status: Status {
        switch self {
        case .motion:
            guard #available(iOS 27.2, *) else { return .allowed } // before that iOS did not ask
            return switch CMMotionManager.authorizationStatus { case .authorized: .allowed; case .notDetermined: .notAsked; default: .denied }
        case .microphone:
            return switch AVAudioApplication.shared.recordPermission { case .granted: .allowed; case .undetermined: .notAsked; default: .denied }
        case .bluetooth:
            return switch CBManager.authorization { case .allowedAlways: .allowed; case .notDetermined: .notAsked; default: .denied }
        case .camera:
            return switch AVCaptureDevice.authorizationStatus(for: .video) { case .authorized: .allowed; case .notDetermined: .notAsked; default: .denied }
        case .localNetwork, .notifications: return .unknown
        }
    }

    static func notificationStatus() async -> Status {
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .notDetermined: .notAsked
        case .denied: .denied
        default: .allowed
        }
    }
}
