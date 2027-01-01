#if canImport(SwiftUI)
import SwiftUI

/// Always-dark instrument look. One warm accent for "something moved"; everything else stays quiet.
public enum Theme {
    public static let ink = Color(red: 0.055, green: 0.067, blue: 0.075)
    public static let panel = Color(red: 0.094, green: 0.110, blue: 0.122)
    public static let line = Color(red: 0.200, green: 0.226, blue: 0.240)
    public static let text = Color(red: 0.925, green: 0.930, blue: 0.910)
    public static let dim = Color(red: 0.600, green: 0.630, blue: 0.630)
    /// Motion detected.
    public static let motion = Color(red: 1.000, green: 0.640, blue: 0.250)
    /// Sensor healthy / quiet.
    public static let calm = Color(red: 0.420, green: 0.760, blue: 0.690)
    public static let warn = Color(red: 0.960, green: 0.420, blue: 0.360)
    public static let corner: CGFloat = 14
    public static let gutter: CGFloat = 16
    public static func reading(_ size: CGFloat = 44) -> Font { .system(size: size, weight: .medium, design: .rounded).monospacedDigit() }
}

public extension EnvironmentValues {
    /// Set by the shell, whose own demo banner stays above every screen. A module screen shown without it says so itself.
    @Entry var demoIsAnnounced = false
}

/// Goes on top of every module screen that shows simulated values.
public struct DemoNotice: View {
    @Environment(\.demoIsAnnounced) private var isAnnounced
    public init() {}
    public var body: some View {
        if !isAnnounced {
            Text(L("DEMO: gerçek ölçüm değil", "DEMO: not a real measurement")).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
                .frame(maxWidth: .infinity).padding(10)
                .background(Theme.text, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
        }
    }
}

public extension View {
    func panel() -> some View {
        padding(Theme.gutter).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
    }
}
#endif
