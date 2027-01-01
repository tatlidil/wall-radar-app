import Foundation
import Combine
import RadarKit
import ContactCore
import ContactUI
import LinkUI
import RadioUI
import SonarUI
import XrayUI

// Everything the shell knows about one certain engine is in this file.

extension ContactEngine: @retroactive DemoCapable {
    public func setDemo(_ on: Bool) { stop(); isDemo = on }
}

extension RadioEngine: @retroactive DemoCapable {}

extension XrayEngine: @retroactive DemoCapable {
    public func setDemo(_ on: Bool) { if on { loadSample() } else { unloadSample() } }
}

extension Sensors {
    /// The other phone's coordinates and drawings meet in the scan's frame.
    func connectModules(plan: @escaping () -> FloorPlan?) -> Set<AnyCancellable> {
        var bag: Set<AnyCancellable> = []
        link.worldMapProvider = { [weak xray] in
            guard let data = xray?.worldMapData else { throw CocoaError(.fileNoSuchFile) }
            return data
        }
        // Marking floor points by hand uses the see-through view's camera, so there is still only one AR session.
        // An unfinished scan owns that camera: starting Xray would resume the walk unseen instead of finding the place.
        link.onViewerCameraWanted = { [weak self] on in
            guard let self else { return }
            self.viewerCameraWanted = on
            guard !self.xray.phase.isWalk else { return }
            if on { self.start(.xray) } else { self.stop(.xray) }
        }
        // The scan that was being saved is ready now, so the camera can open after all.
        xray.$phase.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] phase in
            MainActor.assumeIsolated {
                if let self, self.viewerCameraWanted, phase == .map, self.saving { self.start(.xray) }
                self?.saving = phase == .saving
            }
        }.store(in: &bag)
        link.viewerWorldProvider = { [weak xray] in
            guard let xray else { return nil }
            let isOpen = xray.phase == .locating || xray.phase == .looking
            let blocked: Phrase? = switch xray.state { case .paused(let why), .unavailable(let why): why; default: nil }
            let walk: Phrase? = switch xray.phase {
            case .scanning, .scanPaused: Phrase("Röntgen ekranında yarım kalan bir tarama var. Önce onu bitir ya da bırak.",
                                                "There is an unfinished scan on the X-ray screen. Finish it or discard it first.")
            case .saving: Phrase("Tarama kaydediliyor. Bekle.", "Saving the scan. Wait.")
            default: nil
            }
            return ViewerWorld(session: isOpen ? xray.session : nil, isAligned: xray.viewerSession != nil,
                               advice: walk ?? xray.problem ?? xray.advice?.hint ?? blocked)
        }
        // The room phone needs its own camera; nothing else may hold hardware then.
        link.onNodeWillStart = { [weak self] in self?.all.values.filter { $0.kind != .camera }.forEach { $0.stop() } }
        // One microphone owner. These run before the new owner opens it, also when a screen starts its own engine.
        contact.onWillStart = { [weak sonar] in if let sonar, sonar.isActive { sonar.stop() } }
        sonar.onWillStart = { [weak self] in
            guard let self, self.contact.isWanted else { return }
            self.contact.stop()
            self.wallGaveWay = true
        }
        sonar.onDidStop = { [weak self] in
            guard let self, self.wallGaveWay else { return }
            self.start(.contact)
        }
        xray.onWorldMapSaved = { [weak link] _ in link?.viewerWorldDidReset() }
        link.$sharedCamera.combineLatest(link.$connectedRoom).receive(on: DispatchQueue.main).sink { [weak self] camera, name in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.xray.subjectCamera = camera?.position
                // Its measured place decides which room the camera is in; until both phones share the scan's frame,
                // the name the user gave the room phone does, if a room has the same name.
                let measured = camera.flatMap { plan()?.room(at: SIMD2($0.position.x, $0.position.z))?.id }
                let named = name.flatMap { name in
                    ((plan()?.rooms.map(\.room) ?? []) + self.radio.rooms).first { $0.name.isSameName(as: name) }?.id
                }
                let room = measured ?? (camera == nil ? named : nil) ?? name.map(self.cameraRoom)
                if self.link.roomID != room { self.link.roomID = room }
            }
        }.store(in: &bag)
        link.$subjectWidths.receive(on: DispatchQueue.main).sink { [weak xray] widths in
            MainActor.assumeIsolated { xray?.subjectWidths = widths }
        }.store(in: &bag)
        return bag
    }

    /// Rooms the user named for the Bluetooth devices or for the room phone, for homes without a scan.
    func roomName(_ id: UUID) -> String? { radio.rooms.first { $0.id == id }?.name ?? cameraRooms.first { $0.id == id }?.name }

    /// The name the user gave the room phone, when no scan and no device knows that room. Stands for no place on a plan.
    private func cameraRoom(_ name: String) -> UUID {
        if let known = cameraRooms.first(where: { $0.name.isSameName(as: name) }) { return known.id }
        let new = Room(name: name)
        cameraRooms.append(new)
        return new.id
    }

    /// A cat or dog the contact microphone recognised by voice within the last seconds.
    func animalVoice(at now: Date = .now) -> RadarKit.Subject? { contact.sounds.latest(within: 5, of: now)?.subject }
}

private extension XrayPhase {
    /// A new scan is being made, waits unfinished or is being written.
    var isWalk: Bool { self == .scanning || self == .scanPaused || self == .saving }
}

private extension String {
    func isSameName(as other: String) -> Bool {
        let a = trimmingCharacters(in: .whitespacesAndNewlines), b = other.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.compare(b, options: .caseInsensitive, locale: Locale(identifier: "tr_TR")) == .orderedSame
    }
}

extension LinkEngine: @retroactive SubjectSource {
    public var trackedSubjects: AnyPublisher<[TrackedSubject], Never> { $subjects.eraseToAnyPublisher() }
}
