import Foundation
import Combine
import RadarKit
import SonarUI
import ContactUI
import RadioUI
import LinkUI
import XrayUI

/// One engine without its concrete type.
@MainActor struct EngineHandle {
    let kind: SensorKind
    let start: () -> Void
    let stop: () -> Void
    let current: () -> SensorState
    let isWanted: () -> Bool
    let states: AnyPublisher<SensorState, Never>
    let evidence: AnyPublisher<Evidence, Never>
    let setDemo: ((Bool) -> Void)?

    init<E: SensorEngine>(_ engine: E) {
        kind = engine.kind
        start = { engine.start() }
        stop = { engine.stop() }
        current = { engine.state }
        isWanted = { engine.isWanted }
        // objectWillChange fires before the value is set, so read it one main-queue turn later.
        states = engine.objectWillChange.receive(on: DispatchQueue.main)
            .map { _ in MainActor.assumeIsolated { engine.state } }
            .prepend(engine.state).removeDuplicates().eraseToAnyPublisher()
        evidence = engine.evidence.receive(on: DispatchQueue.main).eraseToAnyPublisher()
        setDemo = (engine as? DemoCapable).map { d in { d.setDemo($0) } }
    }
}

/// Owns the five engines and the rules between them. The wall sensor and radio exist from the start; the other three
/// open cameras, networks and graphics, so they are made after the first picture is on screen (`makeRest`).
@MainActor final class Sensors {
    let contact = ContactEngine(), radio = RadioEngine()
    private(set) lazy var sonar = SonarEngine()
    private(set) lazy var link = LinkEngine()
    private(set) lazy var xray = XrayEngine()
    /// Runs a simulated room through the real processing; plays and records nothing.
    private(set) lazy var demoSonar = SonarEngine(demo: true)
    private(set) var all: [SensorKind: EngineHandle]

    init() { all = [.contact: EngineHandle(contact), .radio: EngineHandle(radio)] }

    /// Returns the new ones, nothing the second time.
    func makeRest() -> [EngineHandle] {
        guard all.count == 2 else { return [] }
        let new = [EngineHandle(sonar), EngineHandle(link), EngineHandle(xray)]
        for e in new { all[e.kind] = e }
        return new
    }

    func state(_ kind: SensorKind) -> SensorState { all[kind]?.current() ?? .idle }
    /// What the user switched on, whether or not it can work right now.
    func isOn(_ kind: SensorKind) -> Bool { all[kind]?.isWanted() ?? false }
    var on: Set<SensorKind> { Set(all.keys.filter(isOn)) }
    /// What to bring back after the app was left or the demo was closed. Sonar and the see-through view start only by hand.
    var worthResuming: Set<SensorKind> { on.subtracting([.sonar, .xray]).union(wallGaveWay ? [.contact] : []) }
    /// Really measures or is about to. A viewer that only looks for its room phone does not, and neither does radio without
    /// a chosen device.
    func isMeasuring(_ kind: SensorKind) -> Bool {
        guard isOn(kind) else { return false }
        let state = state(kind)
        switch kind {
        case .xray: return false
        case .camera: return state == .running
        case .radio where !hasRadioDevices: return false
        case .contact, .radio, .sonar: if case .unavailable = state { return false } else { return state != .idle }
        }
    }
    /// Rooms known only by the name of the room phone in them. The ids live until the app is closed.
    var cameraRooms: [Room] = []
    /// The Link screen is marking floor points and needs the see-through camera.
    var viewerCameraWanted = false
    /// Xray's last seen phase was `.saving`.
    var saving = false
    /// Sonar took the microphone from a running wall sensor, which comes back when sonar has stopped.
    var wallGaveWay = false

    /// Contact listens to the microphone that sonar fills with its own chirps, so they never run together:
    /// each stops the other before it opens the microphone (`onWillStart`), and the one asked for last wins.
    func start(_ kind: SensorKind) {
        if kind == .contact { wallGaveWay = false }
        if kind == .xray, xray.holdsHardware { return }
        // Switched on but refused, by a missing permission for example: this is another try.
        if case .unavailable = state(kind), isOn(kind) { all[kind]?.stop() }
        all[kind]?.start()
    }
    func stop(_ kind: SensorKind) {
        if kind == .contact { wallGaveWay = false }
        all[kind]?.stop()
    }
    func stopAll() { wallGaveWay = false; all.values.forEach { $0.stop() } }
    /// The see-through view has the camera open.
    var holdsCamera: Bool { all[.xray] != nil && xray.holdsHardware }
}
