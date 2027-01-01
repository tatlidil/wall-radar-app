import SwiftUI
import RadarKit

/// Two pages: the language, then what the user came for. Asks for no permission; iOS does that when something needs one.
struct FirstLaunchView: View {
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var language: LanguageStore
    @State var page: FirstLaunchPage
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch page { case .language: languages; case .choices: choices }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.gutter).padding(.top, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
            Group {
                switch page {
                case .language: Button(L("Devam", "Continue")) { withAnimation(.easeInOut(duration: 0.2)) { page = .choices } }.buttonStyle(Wide())
                case .choices: Button(L("Önce bir bakayım", "Just look around")) { app.finishFirstLaunch() }.buttonStyle(Wide(filled: false))
                }
            }.padding(Theme.gutter)
        }
        .background(Theme.ink.ignoresSafeArea())
        .foregroundStyle(Theme.text)
        .id(language.current)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private var languages: some View {
        Text("Duvar").font(Theme.reading(46)).foregroundStyle(Theme.calm).accessibilityAddTraits(.isHeader)
        Text(L("Duvarın arkasında kıpırdayanı ve evcil hayvanının sesini dinler.", "Listens for movement behind a wall, and for your pet."))
            .font(.title3).foregroundStyle(Theme.dim).padding(.bottom, 16)
        LanguageRows()
        Text(L("Sonra Ayarlar’dan değiştirebilirsin.", "You can change this later in Settings.")).font(.footnote).foregroundStyle(Theme.dim)
    }

    @ViewBuilder private var choices: some View {
        Text(L("Ne yapmak istiyorsun?", "What do you want to do?")).font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
            .padding(.bottom, 6)
        choice("pawprint", L("Evcil hayvanımı dinle", "Listen for my pet"),
               L("Miyavlama ve havlamayı tanır. Sessiz duran hayvanı fark etmez.", "Recognises meows and barks. It misses a pet that is quiet.")) { app.livePath = [.contact]; app.tab = .live }
        choice("hand.tap", L("Duvarı test et", "Test the wall"),
               L("Adımlar bu duvardan geçiyor mu? Her duvar iletmez.", "Do steps come through this wall? Not every wall carries them.")) { app.openWallCheck() }
        choice("iphone.gen3.badge.play", L("İkinci telefonla izle", "Watch with a second phone"),
               L("En kesin yol. Odaya bırakacağın eski bir iPhone gerekir.", "The surest way. Needs an old iPhone that stays in the room.")) { app.livePath = [.link]; app.tab = .live }
        choice("play.circle", L("Demoyu izle", "Watch the demo"),
               L("Uydurma verilerle. Hiçbir şey ölçülmez.", "With made-up data. Nothing is measured.")) { app.startDemo() }
    }

    private func choice(_ icon: String, _ title: String, _ limit: String, go: @escaping () -> Void) -> some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        return Button { app.finishFirstLaunch(); go() } label: {
            layout {
                Image(systemName: icon).font(.title2).foregroundStyle(Theme.calm).frame(minWidth: 34).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(limit).font(.subheadline).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
                }
            }
            .multilineTextAlignment(.leading).panel()
        }
        .buttonStyle(Pressable())
        .accessibilityElement(children: .combine)
    }
}
