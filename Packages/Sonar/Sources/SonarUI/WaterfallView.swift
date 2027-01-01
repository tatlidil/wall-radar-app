#if os(iOS)
import RadarKit
import SonarCore
import SwiftUI

struct WaterfallColumn {
    /// About 20 s at one reading per 0.12 s.
    static let kept = 168
    /// Strength per distance row relative to the detection threshold, dB. Nil while blind.
    let excess: [Float]?

    init(_ r: SonarReading) {
        excess = r.status == .measuring && !r.profile.isEmpty ? r.profile.map { $0 - Float(r.thresholdDB) } : nil
    }
}

/// Time runs to the right, distance upwards. Only what the microphone measured is drawn.
/// Echoes and scale are separate layers: the echoes change eight times a second, the scale hardly ever.
struct WaterfallView: View {
    let live: SonarLive
    @Environment(\.locale) private var locale

    var body: some View {
        Color.clear
            .overlay { Echoes(live: live).padding(WaterfallScale.margins) }
            .overlay { WaterfallScale(reach: live.face?.reach, language: .current).equatable() }
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .accessibilityElement()
            .accessibilityLabel(L("Son 20 saniyenin yankı grafiği", "Echo graph of the last 20 seconds"))
            .accessibilityValue(live.face?.target.map { L("Hareket \(SonarText.metres($0.range)) metrede", "Movement at \(SonarText.metres($0.range)) metres") } ?? L("Hareket çizilmedi", "No movement drawn"))
    }
}

/// Lines, numbers and the estimated limit.
private struct WaterfallScale: View, @MainActor Equatable {
    /// The processor's shown distances (`SonarProcessor.displayedRange`), the same for every sample rate to within a few cm.
    static let near = 0.4, far = 6.0
    static let margins = EdgeInsets(top: 4, leading: 38, bottom: 20, trailing: 0)
    let reach: Double?
    let language: AppLanguage

    static func == (a: WaterfallScale, b: WaterfallScale) -> Bool { a.reach == b.reach && a.language == b.language }

    var body: some View {
        Canvas { context, size in
            let m = Self.margins
            let plot = CGRect(x: m.leading, y: m.top, width: size.width - m.leading, height: size.height - m.top - m.bottom)
            func y(_ metres: Double) -> CGFloat { plot.maxY - plot.height * (metres - Self.near) / (Self.far - Self.near) }
            func line(_ metres: Double) -> Path { Path { $0.move(to: CGPoint(x: plot.minX, y: y(metres))); $0.addLine(to: CGPoint(x: plot.maxX, y: y(metres))) } }
            for metres in 1...6 {
                context.stroke(line(Double(metres)), with: .color(Theme.line.opacity(0.7)), lineWidth: 0.5)
                context.draw(Text(verbatim: "\(metres) m").font(.caption2.monospacedDigit()).foregroundStyle(Theme.dim),
                             at: CGPoint(x: plot.minX - 6, y: max(y(Double(metres)), 10)), anchor: .trailing)
            }
            context.draw(Text(L("20 sn önce", "20 s ago")).font(.caption2).foregroundStyle(Theme.dim),
                         at: CGPoint(x: plot.minX, y: size.height), anchor: .bottomLeading)
            context.draw(Text(L("şimdi", "now")).font(.caption2).foregroundStyle(Theme.dim),
                         at: CGPoint(x: plot.maxX, y: size.height), anchor: .bottomTrailing)
            if let reach, reach > Self.near, reach < Self.far {
                context.stroke(line(reach), with: .color(Theme.calm), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                context.draw(Text(L("tahmini sınır", "estimated limit")).font(.caption2).foregroundStyle(Theme.calm),
                             at: CGPoint(x: plot.minX + 6, y: y(reach) - 2), anchor: .bottomLeading)
            }
        }
    }
}

private struct Echoes: View {
    let live: SonarLive

    var body: some View {
        let share = live.target.map { ($0 - WaterfallScale.near) / (WaterfallScale.far - WaterfallScale.near) }
        ZStack {
            Theme.ink
            if let image = Self.image(live.columns) { Image(decorative: image, scale: 1).resizable().interpolation(.none) }
        }
        .overlay {
            if let share, (0...1).contains(share) {
                GeometryReader { g in
                    Theme.text.frame(width: 18, height: 2).position(x: g.size.width - 9, y: g.size.height * (1 - share))
                }
            }
        }
    }

    /// One pixel per reading and distance row, newest at the right, the nearest distance at the bottom.
    static func image(_ columns: [WaterfallColumn]) -> CGImage? {
        guard let rows = columns.lazy.compactMap({ $0.excess?.count }).first ?? (columns.isEmpty ? nil : 112) else { return nil }
        let width = WaterfallColumn.kept
        var pixels = [UInt8](repeating: 0, count: width * rows * 4)
        let start = width - columns.count
        for (c, column) in columns.enumerated() {
            for r in 0..<rows {
                let rgb: SIMD3<Float>
                if let e = column.excess { rgb = colour(e[r]) } else {
                    rgb = (c + r) % 8 < 2 ? SIMD3(0.200, 0.226, 0.240) : SIMD3(0.094, 0.110, 0.122) // Theme.line on Theme.panel
                }
                let i = ((rows - 1 - r) * width + start + c) * 4
                pixels[i] = UInt8(rgb.x * 255); pixels[i + 1] = UInt8(rgb.y * 255); pixels[i + 2] = UInt8(rgb.z * 255)
                pixels[i + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Grey-green below the detection threshold, the motion accent only above it.
    private static func colour(_ excess: Float) -> SIMD3<Float> {
        let ink = SIMD3<Float>(0.055, 0.067, 0.075), quiet = SIMD3<Float>(0.16, 0.24, 0.23), motion = SIMD3<Float>(1.0, 0.64, 0.25)
        if excess < 0 { return ink + (quiet - ink) * max(1 + excess / 8, 0) }
        return motion * (0.45 + 0.55 * min(excess / 15, 1))
    }
}
#endif
