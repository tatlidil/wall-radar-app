#if os(iOS)
import Testing
import Foundation
import MetalKit
import SwiftUI
import simd
import RadarKit
@testable import XrayCore
@testable import XrayUI

extension UITests {
/// What the engine does around the camera, which a simulator does not have.
@MainActor @Suite(.serialized) struct EngineTests {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var store: ScanStore { ScanStore(root: root) }

    func until(_ done: () -> Bool) async throws { for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(25)) } }
    func engine() async throws -> XrayEngine {
        let e = XrayEngine(store: store)
        try await until { e.phase != .loading }
        try await Task.sleep(for: .milliseconds(200))
        return e
    }
    func tick(_ e: XrayEngine, _ tracking: TrackingNow = .normal) {
        e.tick(.init(time: .greatestFiniteMagnitude, tracking: tracking, transform: matrix_identity_float4x4, light: 900, mapping: .mapped, centreDepth: nil))
    }
    /// Returns once everything that was to be written is written.
    func written(_ e: XrayEngine) async { await withCheckedContinuation { k in e.harvester.afterwards { k.resume() } } }

    // MARK: smooth-4, smooth-8

    @Test func theRendererIsBuiltOnceAndNotOnTheMainThread() async throws {
        let e = try await engine()
        guard case .idle = e.drawing else { Issue.record("nothing may be built before the screen opens"); return }
        let clock = ContinuousClock(), start = clock.now
        e.prepareDrawing()
        #expect(clock.now - start < .milliseconds(4))
        #expect(!e.isDrawingReady)
        // The main thread keeps turning meanwhile.
        var longest = Duration.zero, last = clock.now
        for _ in 0..<2000 where !e.isDrawingReady {
            try await Task.sleep(for: .milliseconds(2))
            longest = max(longest, clock.now - last); last = clock.now
        }
        print("renderer ready after", last - start, "longest main thread gap", longest)
        #expect(longest < .milliseconds(250))
        guard case .ready(let first) = e.drawing else { Issue.record("no renderer"); return }
        e.prepareDrawing()
        guard case .ready(let second) = e.drawing else { Issue.record("renderer was thrown away"); return }
        #expect(first === second)
    }

    @Test func aPausedWalkIsOneStillPicture() async throws {
        let e = try await engine()
        e.prepareDrawing()
        try await until { e.isDrawingReady }
        guard case .ready(let renderer) = e.drawing else { Issue.record("no renderer"); return }
        let v = XrayMetalView(engine: e, renderer: renderer)
        #expect(!v.isPaused)
        e.layoutCheck(.scanning)
        #expect(!v.isPaused && !v.enableSetNeedsDisplay)
        e.pauseScan()
        #expect(e.phase == .scanPaused && v.isPaused && v.enableSetNeedsDisplay)
        e.layoutCheck(.scanning)
        #expect(!v.isPaused && !v.enableSetNeedsDisplay)
    }

    // MARK: device-12

    @Test func aHotPhoneIsToldAndACriticalOnePausesTheWalk() async throws {
        let e = try await engine()
        var heat = ProcessInfo.ThermalState.fair
        e.thermalState = { heat }
        e.takeUp(SyntheticHome.sampleScan(at: 0), SyntheticHome.sampleScan(at: 0).mesh(), nil)
        #expect(e.phase == .scanning)
        e.advance(); tick(e)
        #expect(e.advice == nil && e.pose != nil)
        heat = .serious
        tick(e)
        #expect(e.advice?.title.text == "Telefon ısındı" && e.phase == .scanning)
        heat = .critical
        tick(e)
        #expect(e.phase == .scanPaused && e.problem == XrayEngine.tooHot && !e.holdsHardware)
        #expect(e.mappedRooms.count == 3)
        e.resumeScan()
        #expect(e.phase == .scanPaused && e.problem == XrayEngine.tooHot)
    }

    // MARK: recovery-5

    @Test func anUnfinishedWalkIsOfferedAfterTheAppWasClosed() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = SyntheticHome.sampleScan(at: 0)
        store.beginWalk()
        let e = try await engine()
        #expect(e.unfinished == nil && e.problem?.text.contains("saklanamadı") == true)
        e.takeUp(sample, sample.mesh(), nil)
        e.writeDraft(worldMap: Data([7]))
        await written(e)
        let next = try await engine()
        guard case .draft(_, let rooms)? = next.unfinished else { Issue.record("not offered"); return }
        #expect(rooms == ["Salon", "Yatak odası", "Koridor"] && next.phase == .noScan && next.problem == nil)
        let d = try #require(try store.loadDraft())
        #expect(d.scan.id == sample.id && d.scan.rooms == sample.rooms && d.worldMap == Data([7]))
        #expect(d.scan.mesh().faces.count > sample.mesh().faces.count / 2)
        next.discardUnfinished()
        await written(next)
        #expect(try store.loadDraft() == nil)
        let last = try await engine()
        #expect(last.unfinished == nil && last.problem == nil)
    }

    @Test func aFinishedWalkLeavesNoDraft() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = SyntheticHome.sampleScan(at: 0), e = try await engine()
        e.takeUp(sample, sample.mesh(), nil)
        e.writeDraft(worldMap: Data([7]))
        e.layoutCheck(.saving)
        e.save(worldMap: Data([8]), anchors: [])
        try await until { e.phase == .map }
        #expect(e.phase == .map && !e.isWanted && e.worldMapData == Data([8]))
        #expect(try store.loadDraft() == nil && store.loadScan()?.id == sample.id)
    }

    @Test func aFullPhoneKeepsTheWalkAndSavesItLater() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = SyntheticHome.sampleScan(at: 0), e = try await engine()
        e.takeUp(sample, sample.mesh(), nil)
        // A file where the folder belongs: nothing can be written.
        try Data().write(to: root)
        e.layoutCheck(.saving)
        e.save(worldMap: Data([8]), anchors: [])
        try await until { e.phase == .scanPaused }
        #expect(e.phase == .scanPaused && e.canSaveAgain && e.problem != nil && e.mappedRooms.count == 3)
        try FileManager.default.removeItem(at: root)
        e.saveAgain()
        try await until { e.phase == .map }
        #expect(e.phase == .map && !e.canSaveAgain && e.problem == nil && e.worldMapData == Data([8]))
    }

    // MARK: Contract

    @Test func isWantedLastsFromStartToStop() async throws {
        let e = try await engine()
        #expect(!e.isWanted)
        e.start()
        #expect(e.isWanted)
        e.stop()
        #expect(!e.isWanted)
        e.layoutCheck(.scanning); e.start()
        e.thermalState = { .critical }
        e.advance(); tick(e)
        #expect(e.phase == .scanPaused && e.isWanted)
        e.stop()
        #expect(!e.isWanted)
    }

    @Test func screensSpeakBothLanguages() async throws {
        let e = try await engine()
        for l in AppLanguage.allCases {
            let i = AppLanguage.using(l) { ImageRenderer(content: XrayScreen(engine: e).frame(width: 390, height: 780)).uiImage }
            #expect(i != nil)
            #expect(AppLanguage.using(l) { XrayScreen.metres(2.34) } == (l == .turkish ? "2,3 m" : "2.3 m"))
        }
    }
}
}
#endif
