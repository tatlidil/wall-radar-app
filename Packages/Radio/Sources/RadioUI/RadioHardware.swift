#if os(iOS)
import CoreBluetooth
import RadarKit
import RadioCore

/// Listens to Bluetooth advertisements and measures, all on one queue of its own. Only listens: nothing here connects to a device.
/// Nothing is switched on before `set` asks for it, and the motion sensor and the clock only run while Bluetooth is on.
final class RadioWorker: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    struct Job: Sendable, Equatable { var measures = false, picks = false }

    /// Main queue. The number is the run that `set` was called with, so that late values of an old one can be told apart.
    private let onUpdate: @MainActor (RadioUpdate, Int) -> Void
    private let onState: @MainActor (CBManagerState) -> Void

    private let queue = DispatchQueue(label: "duvar.radio", qos: .userInitiated)
    private let motionQueue = OperationQueue()
    // The rest belongs to `queue`.
    private let pipeline: RadioPipeline
    private var own: Set<UUID> = [], names: Set<String> = []
    private var job = Job()
    private var run = 0
    private var keepsBaseline = false
    private var central: CBCentralManager?
    private var timer: DispatchSourceTimer?
    private var motion: MotionSubscription?
    private var motionProblem: Phrase?
    private var lastPacket: TimeInterval = 0
    private var turn = 0

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(book: RadioBook, onUpdate: @escaping @MainActor (RadioUpdate, Int) -> Void, onState: @escaping @MainActor (CBManagerState) -> Void) {
        pipeline = RadioPipeline(book: book)
        self.onUpdate = onUpdate; self.onState = onState
        super.init()
        motionQueue.underlyingQueue = queue; motionQueue.maxConcurrentOperationCount = 1
        learnNames(book)
    }

    // MARK: Control, from main

    /// - Parameter keepsBaseline: false for a fresh start; true when the old quiet recording is worth a try.
    func set(_ new: Job, run: Int, keepsBaseline: Bool) {
        queue.async { [self] in
            if new.measures, !job.measures { self.keepsBaseline = keepsBaseline }
            job = new; self.run = run
            if job == Job() {
                if let central, central.state == .poweredOn { central.stopScan() }
                central?.delegate = nil; central = nil
            } else if central == nil {
                // Our own screen says when Bluetooth is off; the system alert would only repeat it.
                central = CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            }
            adjust()
        }
    }
    func setBook(_ book: RadioBook, renewal: Renewal?) {
        queue.async { [self] in learnNames(book); pipeline.setBook(book, renewal: renewal, now: Self.now) }
    }
    func recalibrate() { queue.async { self.pipeline.recalibrate() } }
    func refuse(_ r: Renewal) { queue.async { self.pipeline.refuse(r) } }

    // MARK: queue

    private func learnNames(_ book: RadioBook) { own = Set(book.emitters.map(\.id)); names = Set(book.emitters.map(\.advertisedName)) }

    private func adjust() {
        let isOn = central?.state == .poweredOn, measures = job.measures && isOn
        pipeline.pick(job.picks && isOn)
        if measures != pipeline.isMeasuring {
            if measures {
                pipeline.start(now: Self.now, keepsBaseline: keepsBaseline)
                keepsBaseline = true
                motionProblem = nil
                motion = MotionHub.shared.subscribe(rate: 10, queue: motionQueue) { [weak self] m in
                    self?.pipeline.motion(m.gravity + m.userAcceleration, time: m.time)
                }
            } else { pipeline.stop(); motion = nil }
        }
        if job != Job(), isOn {
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: RadioPipeline.tickEvery, leeway: .milliseconds(20))
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            scan()
            t.resume()
        } else { timer?.cancel(); timer = nil }
    }

    private func tick() {
        let now = Self.now
        turn += 1
        if job.measures, turn % 5 == 0 { motionProblem = MotionHub.shared.problem }
        // No packet from any device for 10 s: ask for the scan again. Harmless when there really is nobody around.
        if now - lastPacket > 10 { scan() }
        let update = pipeline.tick(now, date: Date().timeIntervalSinceReferenceDate, motionProblem: motionProblem), run = run
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.onUpdate(update, run) } }
    }

    private func scan() {
        guard let central, central.state == .poweredOn else { return }
        central.stopScan()
        lastPacket = Self.now
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        guard c === central else { return }
        let state = c.state
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.onState(state) } }
        adjust()
    }

    /// Everything but own devices and their namesakes is thrown away here, unless the picker is open.
    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        let time = Self.now, id = p.identifier
        guard timer != nil, RadioSample.isValid(rssi.intValue) else { return }
        lastPacket = time
        let isOwn = own.contains(id)
        let name = isOwn && !job.picks ? nil
            : (advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? p.name)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isOwn || job.picks || name.map(names.contains) == true else { return }
        pipeline.ingest(RadioPacket(id: id, name: name, rssi: rssi.intValue, time: time))
    }
}

/// Plays the made-up home. No hardware.
final class RadioDemoPlayer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "duvar.radio.demo", qos: .userInitiated)
    private let onUpdate: @MainActor (RadioUpdate, Int) -> Void
    private var demo: RadioDemo?                    // queue only, like the timer
    private var timer: DispatchSourceTimer?

    init(onUpdate: @escaping @MainActor (RadioUpdate, Int) -> Void) { self.onUpdate = onUpdate }

    func start(run: Int) {
        queue.async { [self] in
            timer?.cancel()
            let demo = RadioDemo()
            self.demo = demo
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: RadioPipeline.tickEvery, leeway: .milliseconds(20))
            t.setEventHandler { [weak self] in
                let update = demo.step(date: Date().timeIntervalSinceReferenceDate)
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.onUpdate(update, run) } }
            }
            timer = t
            t.resume()
        }
    }
    func stop() { queue.async { [self] in timer?.cancel(); timer = nil; demo = nil } }
}
#endif
