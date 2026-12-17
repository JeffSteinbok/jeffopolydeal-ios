import SwiftUI

@main
struct JeffopolyDealApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            if !AppConfiguration.isUnitTestHost {
                AppRootView()
                    #if targetEnvironment(macCatalyst)
                    .frame(minWidth: 960, minHeight: 640)
                    #endif
            }
        }
        #if targetEnvironment(macCatalyst)
        .defaultSize(width: 1280, height: 800)
        .windowResizability(.contentMinSize)
        .commands { GameCommands() }
        #endif
    }
}

#if targetEnvironment(macCatalyst)
private struct LobbyInviteKey: FocusedValueKey {
    typealias Value = URL
}

extension FocusedValues {
    var lobbyInvite: URL? {
        get { self[LobbyInviteKey.self] }
        set { self[LobbyInviteKey.self] = newValue }
    }
}

private struct GameCommands: Commands {
    @FocusedValue(\.lobbyInvite) private var invite

    var body: some Commands {
        CommandMenu("Game") {
            Button("Copy Invite Link") {
                if let invite { UIPasteboard.general.string = invite.absoluteString }
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .disabled(invite == nil)
            Button("Copy Game Code") {
                if let invite, let code = GameWebURL.sharedGameCode(in: invite) {
                    UIPasteboard.general.string = code
                }
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(invite == nil)
        }
    }
}
#endif
