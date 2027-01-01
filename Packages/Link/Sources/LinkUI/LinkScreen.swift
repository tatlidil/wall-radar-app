#if os(iOS)
import SwiftUI
import RadarKit
import LinkCore

public struct LinkScreen: View {
    @ObservedObject var engine: LinkEngine
    public init(engine: LinkEngine) { self.engine = engine }

    public var body: some View {
        ZStack {
            Theme.ink.ignoresSafeArea()
            switch engine.role {
            case nil: RolePicker(engine: engine)
            case .viewer: ViewerView(engine: engine)
            case .node: NodeView(engine: engine)
            }
        }
        .foregroundStyle(Theme.text)
        .preferredColorScheme(.dark)
    }
}

private struct RolePicker: View {
    let engine: LinkEngine
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.gutter) {
                Text(L("İki telefon", "Two phones")).font(.title2.weight(.semibold))
                Text(L("Eski bir telefon öbür odada durur ve kamerasıyla bakar. Sen elindeki telefonda insan, kedi ya da köpeğin nerede olduğunu görürsün.",
                       "An old phone stands in the other room and looks with its camera. On the phone in your hand you see where a person, cat or dog is."))
                    .foregroundStyle(Theme.dim)
                option(L("Elimdeki telefon", "The phone in my hand"), L("Odayı buradan izleyeceğim.", "I will watch the room from here.")) { engine.choose(.viewer) }
                option(L("Oda telefonu", "Room phone"),
                       L("Bu telefon odada kalacak ve kamerası açık olacak.", "This phone stays in the room with its camera on.")) { engine.choose(.node) }
                Text(L("Görüntü oda telefonundan çıkmaz ve kaydedilmez. Yalnızca yer, boy ve dış çizgi gönderilir.",
                       "The picture never leaves the room phone and is not saved. Only place, height and outline are sent."))
                    .font(.footnote).foregroundStyle(Theme.dim)
            }
            .padding(Theme.gutter)
        }
    }

    private func option(_ title: String, _ detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).foregroundStyle(Theme.text)
                Text(detail).font(.subheadline).foregroundStyle(Theme.dim).multilineTextAlignment(.leading)
            }.panel()
        }
        .buttonStyle(.plain)
    }
}

// MARK: Shared pieces

struct PanelButton: View {
    let title: String
    var isMain = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.body.weight(.medium)).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 48).padding(.horizontal, 12)
                .foregroundStyle(isMain ? Theme.ink : Theme.text)
                .background(isMain ? Theme.calm : Theme.line, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

struct SettingsButton: View {
    @Environment(\.openURL) private var openURL
    var body: some View {
        PanelButton(title: L("Ayarlar’ı aç", "Open Settings")) { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }
    }
}

struct FactRow: View {
    let name: String
    let value: String
    var color = Theme.text
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(name).foregroundStyle(Theme.dim)
            Spacer(minLength: 12)
            Text(value).foregroundStyle(color).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}

/// Camera picture with a cross in the middle, for pointing at a floor point.
struct AimView: View {
    let image: CGImage?
    var body: some View {
        ZStack {
            Theme.panel
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() }
            Path { p in p.move(to: CGPoint(x: 22, y: 0)); p.addLine(to: CGPoint(x: 22, y: 44)); p.move(to: CGPoint(x: 0, y: 22)); p.addLine(to: CGPoint(x: 44, y: 22)) }
                .stroke(Theme.motion, lineWidth: 2).frame(width: 44, height: 44)
        }
        .frame(maxWidth: .infinity).aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
        .accessibilityLabel(L("Kamera görüntüsü, ortasında artı işareti", "Camera picture with a cross in the middle"))
    }
}
#endif
