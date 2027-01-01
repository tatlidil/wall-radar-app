#if os(iOS)
import SwiftUI
import Combine
import CoreBluetooth
import CoreMotion
import RadarKit
import RadioCore

/// What changes while measuring, apart from the engine so that the shell does not redraw with it. Each part is only set when
/// it differs, and a view is redrawn only for the parts it reads.
@MainActor @Observable public final class RadioLive {
    public internal(set) var face: RadioFace?
    public internal(set) var traces = RadioTraces()
    /// Filled only while the picker is open. Never stored.
    public internal(set) var candidates: [RadioCandidate] = []
}

/// Movement near the radio paths between this phone and the user's own Bluetooth devices. All work is done off the main thread.
@MainActor public final class RadioEngine: SensorEngine {
    public let kind: SensorKind = .radio
    @Published public private(set) var state: SensorState = .idle
    /// Also true while no device is chosen; then nothing runs, and measuring begins with the first device.
    @Published public private(set) var isWanted = false
    @Published public private(set) var isDemo = false
    /// Why Bluetooth cannot be used, also while only the picker is open.
    @Published public private(set) var bluetoothProblem: Phrase?
    /// Switched off, nothing worse: measuring begins by itself once it is on.
    @Published public private(set) var isBluetoothOff = false
    @Published public private(set) var isBluetoothDenied = false
    /// Without the motion permission a phone in the hand looks like movement at home, so nothing is measured.
    @Published public private(set) var isMotionDenied = false
    /// A permission is what stands in the way: offer the way to Settings.
    public var needsSettings: Bool { isBluetoothDenied || isMotionDenied }
    public let live = RadioLive()

    @Published private var stored: RadioBook
    /// Own devices and rooms. In demo mode this shows the demo home; the real one stays untouched.
    public var book: RadioBook { isDemo ? RadioDemo.book : stored }

    private let subject = PassthroughSubject<Evidence, Never>()
    public var evidence: AnyPublisher<Evidence, Never> { subject.eraseToAnyPublisher() }

    private lazy var worker = RadioWorker(book: stored, onUpdate: { [weak self] in self?.received($0, $1) }, onState: { [weak self] in self?.bluetoothChanged($0) })
    private lazy var player = RadioDemoPlayer { [weak self] in self?.received($0, $1) }
    private var run = 0
    private var isPicking = false
    private var inBackground = false
    private var bluetooth: CBManagerState = .unknown
    /// `Uptime`: a phone that slept for hours has not just been put down.
    private var stoppedAt: TimeInterval?
    private var bag: Set<AnyCancellable> = []

    public init() {
        stored = RadioBook.load()
        let center = NotificationCenter.default
        center.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.background(true) } }.store(in: &bag)
        center.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.background(false) } }.store(in: &bag)
    }

    // MARK: Control

    public func start() {
        guard !isWanted else { return }
        isWanted = true; run += 1
        live.face = nil; live.traces = RadioTraces()
        if isDemo {
            set(.calibrating(0))
            if !inBackground { player.start(run: run) }
        } else {
            // After a short stop the old quiet recording is checked, not thrown away.
            refresh(keepsBaseline: stoppedAt.map { Uptime.now - $0 < 1800 } ?? false)
        }
    }

    public func stop() {
        guard isWanted else { return }
        isWanted = false; run += 1
        live.face = nil
        if isDemo { player.stop() } else {
            // Without devices nothing ran, and an older recording is as old as it was.
            if !stored.emitters.isEmpty { stoppedAt = Uptime.now }
            isMotionDenied = false
            refresh()
        }
        set(.idle)
    }

    /// Learns the quiet state again.
    public func recalibrate() {
        if isDemo { if isWanted { player.start(run: run) } } else { worker.recalibrate() }
    }

    /// A simulated home through the real processing. All evidence is marked as simulated. The real quiet recording is kept and
    /// tried again afterwards.
    public func setDemo(_ on: Bool) {
        guard on != isDemo else { return }
        stop()
        stopPicking()
        isDemo = on
        live.traces = RadioTraces()
    }

    // MARK: Rooms and own devices

    public var rooms: [Room] { book.rooms }
    @discardableResult public func addRoom(_ name: String) -> Room? { var r: Room?; edit { r = $0.addRoom(name) }; return r }
    public func removeRoom(_ id: UUID) { edit { $0.removeRoom(id) } }
    /// Rooms from the LiDAR scan. Same name = same room, with the scan's id.
    public func adoptRooms(_ rooms: [Room]) { edit { $0.adopt(rooms) } }

    /// "Bu benim".
    public func claim(_ c: RadioCandidate) { edit { $0.save(RadioEmitter(id: c.id, advertisedName: c.name)) } }
    public func save(_ e: RadioEmitter) { edit { $0.save(e) } }
    public func remove(_ id: UUID) { edit { $0.removeEmitter(id) } }
    /// "Evet, aynı cihaz."
    public func confirm(_ r: Renewal) { edit(renewal: r) { $0.renew(r) } }
    public func refuse(_ r: Renewal) {
        worker.refuse(r)
        live.face?.question = nil
    }

    private func edit(renewal: Renewal? = nil, _ change: (inout RadioBook) -> Void) {
        guard !isDemo else { return }
        var b = stored
        change(&b)
        guard b != stored else { return }
        let hadDevices = !stored.emitters.isEmpty
        stored = b
        b.store()
        worker.setBook(b, renewal: renewal)
        live.traces.links = live.traces.links.filter { b.emitter($0.key) != nil }
        if hadDevices == b.emitters.isEmpty { refresh() }
    }

    // MARK: Picker

    public func startPicking() {
        guard !isDemo, !isPicking else { return }
        isPicking = true
        refresh()
    }
    public func stopPicking() {
        guard isPicking else { return }
        isPicking = false
        live.candidates = []
        refresh()
    }

    // MARK: Hardware

    /// The only place that switches it on: with chosen devices or an open picker, and never in the background, where iOS merges
    /// repeated advertisements and there is nothing to measure.
    private func refresh(keepsBaseline: Bool = true) {
        guard !isDemo else { return }
        let hasDevices = !stored.emitters.isEmpty
        let job = RadioWorker.Job(measures: isWanted && hasDevices && !inBackground, picks: isPicking && !inBackground)
        if job == .init() { bluetooth = .unknown }
        worker.set(job, run: run, keepsBaseline: keepsBaseline)
        if isWanted {
            if !hasDevices { live.face = nil; set(.unavailable(Phrase { RadioWording.noDevice })) }
            else if inBackground { live.face = nil; set(.paused(Phrase("Uygulama arka planda, radyo kapalı", "The app is in the background, radio is off"))) }
            else if live.face == nil { set(.paused(Self.preparing)) }
        }
        showBluetooth()
    }
    private static let preparing = Phrase("Bluetooth hazırlanıyor", "Getting Bluetooth ready")

    private func background(_ yes: Bool) {
        guard inBackground != yes else { return }
        inBackground = yes
        if isDemo { if isWanted { if yes { player.stop() } else { player.start(run: run) } } } else { refresh() }
    }

    private func bluetoothChanged(_ s: CBManagerState) {
        guard !inBackground, isPicking || isWanted else { return }
        bluetooth = s
        showBluetooth()
    }

    private func showBluetooth() {
        // Somebody who never uses radio is not told about its permission.
        let isUsed = !inBackground && (isPicking || (isWanted && !stored.emitters.isEmpty))
        let denied = isUsed && (bluetooth == .unauthorized || [.denied, .restricted].contains(CBManager.authorization))
        let off = isUsed && !denied && bluetooth == .poweredOff
        let problem: Phrase? = if denied { Phrase("Bluetooth izni kapalı. Ayarlar’dan Duvar için aç.", "Bluetooth access is off. Turn it on for Duvar in Settings.") }
            else if off { Phrase("Bluetooth bekleniyor. Açınca kendiliğinden başlar.", "Waiting for Bluetooth. Starts by itself once it is on.") }
            else if isUsed, bluetooth == .unsupported { Phrase("Bu cihazda Bluetooth taraması yapılamıyor.", "This device cannot scan for Bluetooth.") }
            else { nil }
        if isBluetoothDenied != denied { isBluetoothDenied = denied }
        if isBluetoothOff != off { isBluetoothOff = off }
        if bluetoothProblem != problem { bluetoothProblem = problem }
        if isWanted, !stored.emitters.isEmpty, !inBackground, let problem { live.face = nil; set(off ? .paused(problem) : .unavailable(problem)) }
    }

    // MARK: Values

    private func received(_ u: RadioUpdate, _ from: Int) {
        guard from == run, !inBackground else { return }
        if let c = u.candidates, isPicking, c != live.candidates { live.candidates = c }
        guard isWanted, isDemo || bluetoothProblem == nil else { return }
        if let r = u.renewal { confirm(r) }
        guard let s = u.state, isDemo || !stored.emitters.isEmpty else { return }
        set(s)
        if let f = u.face, f != live.face { live.face = f }
        if let t = u.traces, t != live.traces { live.traces = t }
        var denied = false
        if case .unavailable = s { denied = Self.isMotionRefused }
        if isMotionDenied != denied { isMotionDenied = denied }
        if let e = u.evidence { subject.send(e) }
    }

    /// The permission for motion data exists from iOS 27.2 on. Asks the class, makes no second motion manager.
    private static var isMotionRefused: Bool {
        guard #available(iOS 27.2, *) else { return false }
        return [.denied, .restricted].contains(CMMotionManager.authorizationStatus)
    }

    private func set(_ s: SensorState) { if s != state { state = s } }
}
#endif
