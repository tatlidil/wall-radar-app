import Foundation
import SwiftUI
import Testing
import RadarKit
@testable import WallRadar

/// walk-3: whatever is measured, nothing below the live values moves.
@MainActor @Suite(.serialized) struct LayoutTests {
    private func height(_ view: some View, _ type: DynamicTypeSize) -> CGFloat {
        let host = UIHostingController(rootView: view.dynamicTypeSize(type).frame(width: 358))
        return host.sizeThatFits(in: CGSize(width: 358, height: 5000)).height.rounded()
    }

    /// The whole story of the demo, a reading every second, and what a stopped sensor has to say.
    private var pictures: [LiveReading.Picture] {
        let script = DemoScript(), plan = DemoScript.plan(at: 0)
        var fusion = FusionEngine(simulated: true), out: [LiveReading.Picture] = [.init(reading: .none(at: 0), place: nil)]
        for i in 0..<170 {
            let t = Double(i) / 2
            for (k, s) in script.states(at: t) { fusion.setState(k, s) }
            for e in script.evidence(at: t, now: t) { fusion.ingest(e, at: t) }
            let r = fusion.evaluate(at: t), names = r.watchedRooms.compactMap { id in plan.rooms.first { $0.id == id }?.room.name }
            if i % 2 == 0 { out.append(.init(reading: r, place: names.isEmpty ? nil : .rooms(names))) }
        }
        var blind = FusionEngine(simulated: true)
        blind.setState(.contact, .unavailable(Phrase("Hareket izni kapalı. Ayarlar’dan Duvar için aç.", "Motion access is off. Turn it on for Duvar in Settings.")))
        out.append(.init(reading: blind.evaluate(at: 0), place: nil))
        blind.setState(.contact, .calibrating(0.4))
        out.append(.init(reading: blind.evaluate(at: 1), place: .path(["Çok uzun adlı bir oda", "Yatak odası"])))
        return out
    }

    @Test(arguments: [DynamicTypeSize.large, .xxxLarge, .accessibility3]) func theStatusCardKeepsItsHeight(_ type: DynamicTypeSize) {
        for language in AppLanguage.allCases {
            AppLanguage.using(language) {
                let all = Set(pictures.map { p in
                    let live = LiveReading()
                    live.show(p)
                    return height(StatusCard(live: live) {}, type)
                })
                #expect(all.count == 1, "\(language) \(all)")
            }
        }
    }

    @Test func aRowOfToolsKeepsItsHeight() {
        let all = Set(["Çalışıyor", "Sessizliği öğreniyor, %4", Route.radio.when,
                       "Hareket izni kapalı. Ayarlar’dan Duvar için aç. Sonra bu ekrana dön ve yeniden başlat."].map {
            height(ToolRow(icon: "ear", title: "Radyo", line: $0), .large)
        })
        #expect(all.count == 1)
    }
}
