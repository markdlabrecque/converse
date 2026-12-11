import AppIntents
import Foundation

struct StartConversationIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Conversation"
    static let description = IntentDescription("Open Converse and start a conversation using your saved server.")
    static let supportedModes: IntentModes = .foreground(.immediate)
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @MainActor
    func perform() async throws -> some IntentResult {
        guard systemContext.currentMode == .foreground else { throw StartError.foregroundUnavailable }
        switch await ConverseApp.requestConversationStart() {
        case .unavailable: throw StartError.foregroundUnavailable
        case .connectionInProgress: throw StartError.connectionInProgress
        case .alreadyInProgress, .accepted: return .result()
        }
    }

    private enum StartError: LocalizedError, CustomLocalizedStringResourceConvertible {
        case foregroundUnavailable, connectionInProgress

        var localizedStringResource: LocalizedStringResource {
            switch self {
            case .foregroundUnavailable: "Open Converse and tap Start conversation again."
            case .connectionInProgress: "Converse is connecting. Try Start conversation again once it connects."
            }
        }
        var errorDescription: String? { String(localized: localizedStringResource) }
    }
}

struct ConverseShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartConversationIntent(),
            phrases: ["Start a conversation with \(.applicationName)"],
            shortTitle: "Start Conversation",
            systemImageName: "mic"
        )
    }
}
