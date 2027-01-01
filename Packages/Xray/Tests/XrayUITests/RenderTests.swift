#if os(iOS)
import Testing
import Foundation
import Metal
import SwiftUI
import simd
import RadarKit
@testable import XrayCore
@testable import XrayUI

/// One after the other: both keep the main thread busy, and one test measures that.
@Suite(.serialized) enum UITests {}

extension UITests {
/// Draws the sample home with the real renderer into a texture and reads pixels back.
/// Set XRAY_SHOTS=<folder> (TEST_RUNNER_XRAY_SHOTS for xcodebuild) to keep the pictures.
@MainActor @Suite(.serialized) struct RenderTests {
    nonisolated static let w = 390, h = 844
    let device: MTLDevice, renderer: XrayRenderer, geometry: ScanGeometry, plan: HousePlan

    init() throws {
        device = try #require(MTLCreateSystemDefaultDevice())
        renderer = try XrayRenderer(device: device)
        let scan = SyntheticHome.sampleScan(at: 0)
        plan = PlanExtractor.plan(scan.mesh(), rooms: scan.rooms)
        geometry = try #require(ScanGeometry(device: device, scan: scan, plan: plan))
    }

    struct Shot { var px: [UInt8]
        func rgb(_ x: Int, _ y: Int) -> SIMD3<Float> { let i = (y * RenderTests.w + x) * 4; return SIMD3(Float(px[i + 2]), Float(px[i + 1]), Float(px[i])) / 255 }
        func count(_ f: (SIMD3<Float>) -> Bool) -> Int { (0..<RenderTests.w * RenderTests.h).filter { f(rgb($0 % RenderTests.w, $0 / RenderTests.w)) }.count }
    }
    static let live = { (c: SIMD3<Float>) in c.x > 0.3 && c.x > c.z * 1.6 && c.x > c.y * 1.15 }

    func picture(eye: SIMD3<Float>, forward: SIMD3<Float>, open: Bool = true) -> XrayPicture {
        let f = simd_normalize(forward), r = simd_normalize(simd_cross(f, SIMD3(0, 1, 0))), up = simd_cross(r, f)
        let view = simd_float4x4(columns: (SIMD4(r.x, up.x, -f.x, 0), SIMD4(r.y, up.y, -f.y, 0), SIMD4(r.z, up.z, -f.z, 0),
                                           SIMD4(-simd_dot(r, eye), -simd_dot(up, eye), simd_dot(f, eye), 1)))
        let tan = SIMD2<Float>(0.36, 0.36 * Float(Self.h) / Float(Self.w)), n: Float = 0.05, z: Float = 40
        let proj = simd_float4x4(columns: (SIMD4(1 / tan.x, 0, 0, 0), SIMD4(0, 1 / tan.y, 0, 0), SIMD4(0, 0, z / (n - z), -1), SIMD4(0, 0, n * z / (n - z), 0)))
        var p = XrayPicture(view: view, projection: proj, eye: eye, viewport: SIMD2(Float(Self.w), Float(Self.h)))
        p.scale = 1; p.geometry = geometry
        if open, let hit = WallFinder.find(plan, from: SIMD2(eye.x, eye.z), towards: SIMD2(f.x, f.z)) {
            p.window = .fitted(hit: hit, aim: f, eye: eye, tanHalfFov: tan, floorY: plan.floorY, ceilingY: plan.ceilingY)
            p.openness = 1
        }
        return p
    }

    func shoot(_ p: XrayPicture, _ name: String) async throws -> Shot {
        func target(_ f: MTLPixelFormat, _ m: MTLStorageMode) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: Self.w, height: Self.h, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]; d.storageMode = m
            return try #require(device.makeTexture(descriptor: d))
        }
        let c = try target(XrayRenderer.colourFormat, .shared), z = try target(XrayRenderer.depthFormat, .private)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = c; pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        // Mid blue-grey stands in for the live camera picture.
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.45, green: 0.47, blue: 0.5, alpha: 1)
        pass.depthAttachment.texture = z; pass.depthAttachment.loadAction = .clear; pass.depthAttachment.clearDepth = 1
        pass.stencilAttachment.texture = z; pass.stencilAttachment.loadAction = .clear
        await withCheckedContinuation { k in renderer.draw(p, pass: pass) { k.resume() } }
        var px = [UInt8](repeating: 0, count: Self.w * Self.h * 4)
        c.getBytes(&px, bytesPerRow: Self.w * 4, from: MTLRegionMake2D(0, 0, Self.w, Self.h), mipmapLevel: 0)
        let ctx = CGContext(data: &px, width: Self.w, height: Self.h, bitsPerComponent: 8, bytesPerRow: Self.w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        if let i = ctx?.makeImage() { keep(UIImage(cgImage: i), name) }
        return Shot(px: px)
    }
    func keep(_ i: UIImage, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["XRAY_SHOTS"] else { return }
        try? i.pngData()?.write(to: URL(fileURLWithPath: dir).appending(path: "\(name).png"))
    }

    let eye = SIMD3<Float>(2.4, 0.2, 2.2)

    @Test func windowShowsTheRoomBehindAndLeavesARim() async throws {
        let s = try await shoot(picture(eye: eye, forward: [1, -0.12, 0]), "look")
        #expect(simd_distance(s.rgb(4, 420), SIMD3(0.45, 0.47, 0.5)) < 0.02)
        #expect(simd_reduce_max(s.rgb(195, 100)) < 0.99)
        // Bright line pixels inside the window: the bedroom is drawn.
        #expect(s.count { $0.x > 0.5 && $0.y > 0.55 } > 1000)
        #expect(s.count(Self.live) == 0)
    }

    @Test func closedWindowLeavesTheCameraPictureAlone() async throws {
        let s = try await shoot(picture(eye: eye, forward: [1, -0.12, 0], open: false), "closed")
        #expect(s.count { simd_distance($0, SIMD3(0.45, 0.47, 0.5)) > 0.02 } == 0)
    }

    @Test func nothingOfTheOwnRoomIsDrawnInTheWindow() async throws {
        // Standing in the bedroom, looking away from the shared wall at the outer wall: the scan has nothing behind it.
        var p = picture(eye: [6, 0.2, 2], forward: [0, 0, -1])
        #expect(p.window != nil)
        p.openness = 1
        let s = try await shoot(p, "outer")
        let inside = (200..<700).flatMap { y in (70..<320).map { s.rgb($0, y) } }
        #expect(inside.allSatisfy { simd_reduce_max($0) < 0.12 })
    }

    @Test func roomTintColoursOnlyThatFloor() async throws {
        var p = picture(eye: eye, forward: [1, -0.25, 0])
        p.tints = [.init(roomID: SyntheticHome.bedroomID, strength: 1, sources: [.radio], age: 0)]
        #expect(try await shoot(p, "tint").count(Self.live) > 1500)
        p.tints = [.init(roomID: SyntheticHome.salonID, strength: 1, sources: [.radio], age: 0)]
        #expect(try await shoot(p, "tint-own").count(Self.live) == 0)
    }

    @Test func subjectIsOutlineOrMarkerAndNeverInFrontOfTheWall() async throws {
        func subject(_ at: SIMD3<Float>, _ o: [SIMD2<Float>]) -> LiveLayer.Seen {
            .init(subject: TrackedSubject(subject: .person, position: at, height: 1.7, outline: o, time: 0, confidence: 1), width: 0.55, opacity: 1)
        }
        var o: [SIMD2<Float>] = []
        for i in 0..<40 { let a = Float(i) / 40 * 2 * .pi; o.append(SIMD2(sin(a) * 0.36 * (1 + 0.3 * cos(3 * a)), 0.5 - 0.5 * cos(a))) }
        var p = picture(eye: eye, forward: [1, -0.12, 0])
        p.seen = [subject([6.3, -1.3, 2.3], o)]
        let body = try await shoot(p, "outline").count(Self.live)
        p.seen = [subject([6.3, -1.3, 2.3], [])]
        let marker = try await shoot(p, "marker").count(Self.live)
        #expect(marker > 80 && body > marker * 3)
        p.seen = [subject([3.6, -1.3, 2.2], o)]
        #expect(try await shoot(p, "own-side").count(Self.live) == 0)
    }

    /// signal-5: the lower half was hidden from the camera, so the lower half of the picture stays empty.
    @Test func hiddenLegsAreNotDrawn() async throws {
        let at = SIMD3<Float>(6.3, -1.3, 2.3), box: [SIMD2<Float>] = [[-0.5, 0], [0.5, 0], [0.5, 1], [-0.5, 1]]
        func rows(_ bottom: Float, _ name: String) async throws -> [Int] {
            let s = TrackedSubject(subject: .person, position: at, height: 1.7, outline: box, time: 0, confidence: 1, outlineBottom: bottom)
            var p = picture(eye: eye, forward: [1, -0.12, 0])
            p.seen = [.init(subject: s, width: 0.55, opacity: 1)]
            let shot = try await shoot(p, name)
            return (0..<Self.h).filter { y in (0..<Self.w).contains { Self.live(shot.rgb($0, y)) } }
        }
        let whole = try await rows(0, "whole"), upper = try await rows(0.85, "behind-sofa")
        #expect(abs(upper.first! - whole.first!) <= 2)
        #expect(abs(Double(upper.count) / Double(whole.count) - 0.5) < 0.06)
    }

    func newEngine() -> XrayEngine { XrayEngine(store: ScanStore(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))) }

    /// ios-8: the camera may be open while the state says "paused".
    @Test func holdsHardwareInEveryPhaseWithTheCameraOpen() async throws {
        let e = newEngine()
        for _ in 0..<200 where e.phase == .loading { try await Task.sleep(for: .milliseconds(50)) }
        for (phase, holds) in [(XrayPhase.scanning, true), (.saving, true), (.locating, true), (.looking, true), (.loading, false), (.noScan, false), (.map, false), (.scanPaused, false)] {
            e.layoutCheck(phase)
            #expect(e.holdsHardware == holds)
        }
    }

    /// ios-9: "Bitir", back to the home screen, and then ARKit has no map to save.
    @Test func leavingDuringSavingNeverLeavesTheCameraOpen() async throws {
        let e = newEngine()
        for _ in 0..<200 where e.phase == .loading { try await Task.sleep(for: .milliseconds(50)) }
        e.layoutCheck(.saving)
        e.stop()
        #expect(e.phase == .saving && e.state == .idle)
        e.save(worldMap: nil, anchors: [])
        #expect(e.phase == .scanPaused && !e.holdsHardware && e.state == .idle)
        #expect(e.problem != nil)
        // The same failure with the screen still open goes on scanning.
        e.layoutCheck(.saving)
        e.save(worldMap: nil, anchors: [])
        #expect(e.phase == .scanning && e.holdsHardware)
        // A mesh that is too small to save: the walk waits, and a stopped sensor stays stopped.
        e.layoutCheck(.saving)
        e.stop()
        e.save(worldMap: Data([1]), anchors: [])
        for _ in 0..<100 where e.phase == .saving { try await Task.sleep(for: .milliseconds(50)) }
        #expect(e.phase == .scanPaused && e.state == .idle)
    }

    /// ios-12: after a memory warning the drawn mesh is gone for the rest of the walk, the scan is not.
    @Test func memoryWarningReallyLetsGoOfTheWires() async throws {
        let e = newEngine()
        for _ in 0..<200 where e.phase == .loading { try await Task.sleep(for: .milliseconds(50)) }
        e.layoutCheck(.scanning)
        let mesh = SyntheticHome.sampleScan(at: 0).mesh()
        func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }
        e.harvester.adopt(mesh); try await settle()
        #expect(e.wires.count == 1 && e.scannedFaces == mesh.faces.count)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        try await settle()
        #expect(e.wires.isEmpty)
        // The next updates of the mesh come in as before, and add no wires.
        e.harvester.adopt(mesh); try await settle()
        #expect(e.wires.isEmpty && e.scannedFaces == 2 * mesh.faces.count)
        #expect(e.problem?.text.contains("Bellek") == true)
        e.harvester.reset()
        e.harvester.adopt(mesh); try await settle()
        #expect(e.wires.count == 1)
    }

    @Test func liveObstacleIsNotCutAway() async throws {
        var p = picture(eye: eye, forward: [1, -0.12, 0])
        // LiDAR image: left half shows something 80 cm away, right half shows the wall.
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: 2, height: 1, mipmapped: false)
        let t = try #require(device.makeTexture(descriptor: d))
        var v: [Float] = [0.8, 2.1]
        t.replace(region: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0, withBytes: &v, bytesPerRow: 8)
        p.depth = t
        let s = try await shoot(p, "occluder")
        #expect(simd_distance(s.rgb(100, 420), SIMD3(0.45, 0.47, 0.5)) < 0.02)
        #expect(simd_distance(s.rgb(290, 420), SIMD3(0.45, 0.47, 0.5)) > 0.1)
    }

    @Test func sampleHomeAppearsOnlyInDemoAndIsLabelled() async throws {
        let e = XrayEngine(store: ScanStore(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)))
        func loaded() async throws { for _ in 0..<200 where e.phase == .loading { try await Task.sleep(for: .milliseconds(50)) } }
        try await loaded()
        #expect(e.phase == .noScan && !e.simulated && e.plan == nil && e.rooms.isEmpty && e.stamp == nil)
        e.loadSample()
        try await loaded()
        #expect(e.phase == .map && e.simulated && e.worldMapData == nil)
        #expect(e.stamp?.contains("Örnek") == true)
        #expect(e.rooms.map(\.name) == ["Salon", "Yatak odası", "Koridor"])
        e.start()
        guard case .unavailable = e.state else { Issue.record("no camera must be reported"); return }
        let now = Date().timeIntervalSinceReferenceDate
        e.setRoomMotion(roomID: SyntheticHome.bedroomID, level: 0.9, source: .radio, time: now)
        e.show([TrackedSubject(subject: .cat, position: [2, -1.3, 3], height: 0.3, outline: [], time: now, confidence: 0.7)])
        #expect(e.live.tints(at: now).count == 1 && e.live.seen(at: now).count == 1)
        #expect(e.viewerSession == nil && e.pose == nil)
        let r = ImageRenderer(content: XrayScreen(engine: e).frame(width: 390, height: 780).environment(\.colorScheme, .dark))
        r.scale = 2
        if let i = r.uiImage { keep(i, "map") }
        let plan = PlanCanvas(plan: try #require(e.plan), tints: e.live.tints(at: now), seen: e.live.seen(at: now),
                              pose: XrayPose(position: [2.4, 0.2, 2.2], forward: [1, 0, 0], time: now)).frame(width: 360, height: 460).background(Theme.ink)
        let r2 = ImageRenderer(content: plan); r2.scale = 2
        if let i = r2.uiImage { keep(i, "plan") }
        e.unloadSample()
        try await loaded()
        #expect(e.phase == .noScan && !e.simulated && e.plan == nil && e.live.isEmpty(at: now))
    }
}
}
#endif
