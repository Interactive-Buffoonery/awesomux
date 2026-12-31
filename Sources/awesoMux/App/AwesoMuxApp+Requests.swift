import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPIAccess
import DesignSystem
import SwiftUI
import UnicodeHygiene
import UniformTypeIdentifiers
import os
@preconcurrency import UserNotifications

enum RecoveryWarningDecision: Equatable {
    case keepSavedFile
    case replaceSavedFile
    case dismissed
}

enum RecoveryReplacementFailurePresentation: Equatable {
    case reviewAfterStateChange
    case retryOrKeep
}

enum RecoveryReplacementIndicatorState: Equatable {
    case hidden
    case review
    case replacing
    case replaced

    static func resolve(
        hasWarning: Bool,
        isReplacing: Bool,
        didSucceed: Bool
    ) -> Self {
        if isReplacing { return .replacing }
        if hasWarning { return .review }
        return didSucceed ? .replaced : .hidden
    }
}

func recoveryReplacementFailurePresentation(
    for error: SessionPersistence.RecoverySnapshotReplacementError
) -> RecoveryReplacementFailurePresentation {
    error == .snapshotTooLarge ? .reviewAfterStateChange : .retryOrKeep
}

enum RecoveryWarningPresentationPolicy {
    static func didPresentAfterReviewRequest(
        hasWarning: Bool
    ) -> Bool? {
        guard hasWarning else { return nil }
        return false
    }
}

func resolveBlockedRecoveryWarningDecision(
    runModal: () -> NSApplication.ModalResponse,
    showArchive: () -> Void,
    copyPath: () -> Void
) -> RecoveryWarningDecision {
    // NSAlert exposes constants for only its first three buttons; additional
    // buttons continue the same sequential response-value convention.
    let fourthButtonResponse = NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1
    while true {
        switch runModal() {
        case .alertFirstButtonReturn:
            return .keepSavedFile
        case .alertSecondButtonReturn:
            return .replaceSavedFile
        case .alertThirdButtonReturn:
            showArchive()
        case let response where response.rawValue == fourthButtonResponse:
            copyPath()
        default:
            return .keepSavedFile
        }
    }
}

func shouldAcknowledgeRecoveryWarning(
    decision: RecoveryWarningDecision,
    allowsAutomaticWritesAfterAcknowledgement permitsWrites: Bool
) -> Bool {
    decision == .keepSavedFile && permitsWrites
}

struct WorkspaceEditRequest: Identifiable, Sendable {
    enum Field: Sendable { case title, emoji }
    let id: TerminalSession.ID
    let title: String
    let field: Field
}

struct PaneEditRequest: Identifiable, Sendable {
    let id = UUID()
    let sessionID: TerminalSession.ID
    let paneID: TerminalPane.ID
    let currentTitle: String
    let isUserEdited: Bool
}

struct WorkspaceGroupCreateRequest: Identifiable, Sendable {
    let id = UUID()
}

struct RemoteWorkspaceGroupCreateRequest: Identifiable, Sendable {
    let id = UUID()
}

struct SSHWorkspaceConnectRequest: Identifiable, Sendable {
    let id = UUID()
    let initialDestination: String?
    let origin: SSHWorkspaceConnectOrigin
    let action: SSHWorkspaceConnectAction

    /// Builds the sheet request for a target whose offer was already consumed
    /// and allowed by `ManagedSSHOfferPolicy`. Consumption and policy live at
    /// the call site so the ask-free auto-connect path can branch on the same
    /// decision without re-reading the pane.
    @MainActor
    static func automaticOffer(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        target: RemoteTarget
    ) -> Self {
        Self(
            initialDestination: target.sshDestination,
            origin: .automaticOffer,
            action: .convertPane(sessionID: sessionID, paneID: paneID)
        )
    }

    @MainActor
    static func managedConversion(
        sessionStore: SessionStore,
        sessionID: TerminalSession.ID? = nil
    ) -> Self? {
        let session =
            if let sessionID {
                sessionStore.session(id: sessionID)
            } else {
                sessionStore.selectedSession
            }
        guard let session,
            sessionStore.selectedSessionID == session.id,
            let target = sessionStore.managedSSHConversionSuggestion(
                sessionID: session.id,
                paneID: session.activePaneID
            )
        else {
            return nil
        }
        return Self(
            initialDestination: target.sshDestination,
            origin: .explicitConversion,
            action: .convertPane(sessionID: session.id, paneID: session.activePaneID)
        )
    }
}

enum SSHWorkspaceConnectOrigin: Sendable {
    case automaticOffer
    case explicitConnection
    case explicitConversion

    var showsRememberActions: Bool {
        self == .automaticOffer
    }
}

enum SSHWorkspaceConnectAction: Sendable {
    case addToGroup(id: SessionGroup.ID, name: String)
    case convertPane(sessionID: TerminalSession.ID, paneID: TerminalPane.ID)

    var groupName: String? {
        switch self {
        case .addToGroup(_, let name): name
        case .convertPane: nil
        }
    }
}

struct WorkspaceGroupRenameRequest: Identifiable, Sendable {
    let id: SessionGroup.ID
    let name: String
}

struct RemoteMarkdownPathOpenRequest: Identifiable, Sendable {
    let id = UUID()
    let sessionID: TerminalSession.ID
    let target: RemoteTarget
    let associatedPaneID: TerminalPane.ID?
    let origin: RemoteMarkdownReadOrigin?
}

struct ProjectTranscriptBrowserContext: Equatable, Sendable {
    let sessionID: TerminalSession.ID
    let paneID: TerminalPane.ID
    let directory: String
    let integrations: AgentIntegrationsConfig
}

struct ProjectTranscriptBrowserRequest: Identifiable, Sendable {
    let id = UUID()
    let context: ProjectTranscriptBrowserContext

    var roots: [AgentProjectTranscripts.Root] {
        [AgentKind.claudeCode, .codex].flatMap { kind in
            AgentTranscriptPaneInputs.resolutionAttempts(
                for: kind, integrations: context.integrations
            ).map { AgentProjectTranscripts.Root(agentKind: $0.kind, configHome: $0.configHome) }
        }
    }
}

struct QuickSettingsRequest: Identifiable, Sendable {
    let id = UUID()
}

extension AwesoMuxApp {
    /// Reads `openWindow` from the window's environment (only available inside
    /// a view) and stashes it where the App-level palette wiring can reach it.
    struct CaptureOpenWindowAction: ViewModifier {
        @Environment(\.openWindow) private var openWindow
        @Binding var action: OpenWindowAction?
        var onCapture: (OpenWindowAction) -> Void

        func body(content: Content) -> some View {
            content.onAppear {
                action = openWindow
                onCapture(openWindow)
            }
        }
    }

    struct AboutCommands: Commands {
        let aboutPanelController: AboutPanelController

        var body: some Commands {
            // Replaces SwiftUI's default About item in the app menu. Presents
            // the controller-owned floating panel (not a Window scene) so
            // placement is deterministic — see AboutPanelController.
            CommandGroup(replacing: .appInfo) {
                Button("About awesoMux") {
                    aboutPanelController.show()
                }
            }
        }
    }

    struct SettingsCommands: Commands {
        @Environment(\.openWindow) private var openWindow
        let reloadConfiguration: () -> Void
        let reloadShortcut: KeyBinding

        var body: some Commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    openWindow(id: AwesoMuxSceneID.settings)
                }
                .keyboardShortcut(",", modifiers: .command)
                Button("Reload Ghostty Configuration", action: reloadConfiguration)
                    .keyboardShortcut(reloadShortcut)
            }
        }
    }

    struct NewWorkspaceCommands: Commands {
        @Environment(\.openWindow) private var openWindow
        let sessionStore: SessionStore
        let appSettingsStore: AppSettingsStore
        let shortcut: KeyBinding

        var body: some Commands {
            CommandGroup(replacing: .newItem) {
                Button("New Workspace") {
                    sessionStore.addSession(
                        groupName: appSettingsStore.workspaces.value.defaultGroup
                    )
                    openWindow(id: AwesoMuxSceneID.primary)
                }
                .keyboardShortcut(shortcut)
            }
        }
    }
}
