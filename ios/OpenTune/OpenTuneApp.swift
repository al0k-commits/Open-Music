import OpenTuneCore
import SwiftUI

@main
struct OpenTuneApp: App {
    @StateObject private var library: Library
    @StateObject private var player: Player
    @StateObject private var together: TogetherController

    init() {
        let library = OpenMusicServices.shared.library
        let player = OpenMusicServices.shared.player
        _library = StateObject(wrappedValue: library)
        _player = StateObject(wrappedValue: player)
        _together = StateObject(wrappedValue: TogetherController(player: player, library: library))
        if ProcessInfo.processInfo.arguments.contains("-uiTestDemo") { player.showDemo() }
        Task {
            let lang = Locale.current.language.languageCode?.identifier ?? "en"
            let region = Locale.current.region?.identifier ?? "US"
            await Innertube.shared.setLocale(language: lang, region: region)
            // Nothing is loaded until the first song: the player script and BotGuard are fetched then.
            await Innertube.shared.setSolver(BrowserSolver())
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .modifier(AppReadability())
                .environmentObject(library)
                .environmentObject(player)
                .environmentObject(player.clock)
                .environmentObject(together)
                .tint(Theme.accent)
        }
    }
}

/**
 * The one library and player every part of the app uses, Siri and Shortcuts
 * included: an intent that starts the app in the background gets the same
 * queue and settings as the screens, never a second player.
 */
@MainActor
final class OpenMusicServices {
    static let shared = OpenMusicServices()

    let library: Library
    let player: Player

    private init() {
        let library = Library()
        self.library = library
        player = Player(library: library)
    }
}

