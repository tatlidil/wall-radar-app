import AVFoundation
import Combine
import CoreBluetooth
import UIKit
import UserNotifications
import ContactUI
import RadarKit
import RadioUI

/// What guard mode needs from the sensors. Tests put a made-up wall in its place.
@MainActor protocol GuardSenses: AnyObject {
    var wallState: SensorState { get }
    /// Switched on, whether or not it works.
    var isWallOn: Bool { get }
    /// Samples of the accelerometer are arriving right now.
    var isWallDelivering: Bool { get }
    /// Why it can never deliver, and whether a permission would change that.
    var wallProblem: Phrase? { get }
    var wallNeedsPermission: Bool { get }
    var isPhoneHandled: Bool { get }
    /// The open microphone is also what keeps iOS from stopping the app when the phone locks.
    var isMicrophoneLive: Bool { get }
    var isMicrophoneDenied: Bool { get }
    var isRadioOn: Bool { get }
    var hasRadioDevices: Bool { get }
    var isBluetoothDenied: Bool { get }
    /// The question for the permission has not been answered yet.
    var isBluetoothAsking: Bool { get }
    /// One value for each bark or meow that was recognised.
    var petCalls: AnyPublisher<RadarKit.Subject, Never> { get }
    /// Also tries again after a refusal.
    func startWall()
    func stopWall()
    /// Learns the quiet level again. The microphone stays open: on a locked phone it might not open a second time.
    func relearnWall()
    func startRadio()
    func stopRadio()
}

/// Everything else guard mode does to the phone. In tests nothing asks and nothing rings.
@MainActor protocol GuardOutlet: AnyObject {
    var uptime: TimeInterval { get }
    /// False also while a question of iOS lies over the app.
    var isAppActive: Bool { get }
    func askMicrophone() async -> Bool
    func askNotifications() async -> Bool
    func areNotificationsAllowed() async -> Bool?
    /// Replaces an earlier message with the same id. `after` seconds, or now.
    func post(id: String, title: String, body: String, sound: Bool, after: TimeInterval?)
    func withdraw(id: String)
    /// Whether iOS may ring and vibrate, for any app, while the microphone is open.
    func allowSystemSounds(_ on: Bool)
    func playSiren(seconds: Int, ended: @escaping @MainActor (_ played: Bool) -> Void)
    func stopSiren()
    /// Some more seconds from iOS while the microphone is closed and the phone locked.
    func holdOn(_ on: Bool)
}

extension Sensors: GuardSenses {
    var wallState: SensorState { contact.state }
    var isWallOn: Bool { isOn(.contact) }
    var isWallDelivering: Bool { isOn(.contact) && MotionHub.shared.isDelivering }
    var wallProblem: Phrase? { MotionHub.shared.problem }
    var wallNeedsPermission: Bool { MotionHub.shared.needsPermission }
    var isPhoneHandled: Bool { contact.isHandled }
    var isMicrophoneLive: Bool { isOn(.contact) && contact.isMicrophoneLive }
    var isMicrophoneDenied: Bool { AVAudioApplication.shared.recordPermission == .denied }
    var isRadioOn: Bool { isOn(.radio) }
    var hasRadioDevices: Bool { !radio.book.emitters.isEmpty }
    var isBluetoothDenied: Bool { [.denied, .restricted].contains(CBManager.authorization) }
    var isBluetoothAsking: Bool { isOn(.radio) && CBManager.authorization == .notDetermined }
    var petCalls: AnyPublisher<RadarKit.Subject, Never> {
        contact.$sounds.dropFirst().compactMap(\.entries.first).removeDuplicates().compactMap { entry in
            switch entry.sound {
            // A cat that purrs does not call anybody.
            case .catPurr: nil
            case let s where s.family == .cat: .cat
            case let s where s.family == .dog: .dog
            default: nil
            }
        }.eraseToAnyPublisher()
    }
    func startWall() { start(.contact) }
    func stopWall() { stop(.contact) }
    func relearnWall() { if isOn(.contact) { contact.relearn() } else { start(.contact) } }
    func startRadio() { start(.radio) }
    func stopRadio() { stop(.radio) }
}

@MainActor final class PhoneOutlet: GuardOutlet {
    private let siren = Siren()
    /// The calls below can wait for the audio server, so they stay off main.
    private let queue = DispatchQueue(label: "guard.sounds", qos: .userInitiated)
    /// The notification service of iOS can keep its caller waiting for seconds. In order, so that a message withdrawn is gone.
    private let messages = DispatchQueue(label: "guard.messages", qos: .userInitiated)
    private var task = UIBackgroundTaskIdentifier.invalid

    var uptime: TimeInterval { Uptime.now }
    var isAppActive: Bool { UIApplication.shared.applicationState == .active }

    func askMicrophone() async -> Bool { await AVAudioApplication.requestRecordPermission() }
    func askNotifications() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }
    func areNotificationsAllowed() async -> Bool? {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        return status == .notDetermined ? nil : status != .denied
    }

    func post(id: String, title: String, body: String, sound: Bool, after: TimeInterval?) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.sound = sound ? .default : nil
        let trigger = after.map { UNTimeIntervalNotificationTrigger(timeInterval: $0, repeats: false) }
        nonisolated(unsafe) let request = UNNotificationRequest(identifier: id, content: c, trigger: trigger)
        // A message that sounds waits until `allowSystemSounds` has gone through, or iOS would swallow its sound.
        if sound, after == nil { queue.async { [messages] in messages.async { UNUserNotificationCenter.current().add(request) } } }
        else { messages.async { UNUserNotificationCenter.current().add(request) } }
    }
    func withdraw(id: String) {
        messages.async { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id]) }
    }
    func allowSystemSounds(_ on: Bool) {
        queue.async {
            let session = AVAudioSession.sharedInstance()
            do { try session.setAllowHapticsAndSystemSoundsDuringRecording(on) } catch {
                // The session may be changing hands just now.
                Thread.sleep(forTimeInterval: 0.2)
                try? session.setAllowHapticsAndSystemSoundsDuringRecording(on)
            }
        }
    }

    func playSiren(seconds: Int, ended: @escaping @MainActor (Bool) -> Void) { siren.play(seconds: seconds, ended: ended) }
    func stopSiren() { siren.stop() }

    func holdOn(_ on: Bool) {
        if on, task == .invalid {
            task = UIApplication.shared.beginBackgroundTask(withName: "guard") { [weak self] in
                MainActor.assumeIsolated { self?.holdOn(false) }
            }
        } else if !on, task != .invalid {
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
    }
}
