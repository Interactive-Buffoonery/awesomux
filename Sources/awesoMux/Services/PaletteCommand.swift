import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import UnicodeHygiene

enum PaletteCommandSelectionScope: Equatable {
    case none
    case workspace
    case pane
    case documentTab
}

@MainActor
struct PaletteCommand: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let keywords: [String]
    let shortcut: KeyBinding?
    let isEnabled: Bool
    /// False when this command has no meaning in the current selection.
    /// Unlike temporary execution blockers, this removes its registry entry.
    let isContextuallyAvailable: Bool
    let selectionScope: PaletteCommandSelectionScope
    let run: @MainActor () -> Void

    init(
        id: String,
        title: String,
        subtitle: String?,
        keywords: [String],
        shortcut: KeyBinding?,
        isEnabled: Bool,
        isContextuallyAvailable: Bool = true,
        selectionScope: PaletteCommandSelectionScope,
        run: @escaping @MainActor () -> Void
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.keywords = keywords
        self.shortcut = shortcut
        self.isEnabled = isEnabled
        self.isContextuallyAvailable = isContextuallyAvailable
        self.selectionScope = selectionScope
        self.run = run
    }
}

extension PaletteCommand {
    static func agentSetupUUID(fromID id: String) -> UUID? {
        guard id.hasPrefix("agentSetup.") else { return nil }
        return UUID(uuidString: String(id.dropFirst("agentSetup.".count)))
    }

    static func agentSetup(
        _ setup: AgentSetup,
        position: Int,
        run: @escaping @MainActor () -> Void
    ) -> PaletteCommand {
        PaletteCommand(
            id: "agentSetup.\(setup.id)",
            title: String(
                format: String(localized: "Launch %@, setup %@", comment: "Launch setup name and list position"), setup.name,
                String(position)),
            subtitle: setup.provider.rawValue,
            keywords: ["agent", "launch", setup.provider.rawValue, setup.name],
            shortcut: nil,
            isEnabled: setup.enabled,
            selectionScope: .pane,
            run: run
        )
    }

    /// Pure factory for a user-defined custom command's palette entry, kept
    /// out of `AwesoMuxApp` so id/title/keyword wiring is unit-testable. The
    /// dot id separator matches the `daemonJump.` precedent. Deliberately
    /// never routed through `PaletteQuickRunDetector` — its `isShellyToken`
    /// heuristic silently rejects valid stored commands like `./script.sh`
    /// or `FOO=1 make`.
    static let customCommandIDPrefix = "customCommand."

    /// Inverse of the factory's id encoding, so the app's palette-miss path
    /// can recognize a custom command that was deleted after palette-open and
    /// route it to the store-backed feedback instead of failing silently.
    static func customCommandUUID(fromID id: PaletteCommand.ID) -> UUID? {
        guard id.hasPrefix(customCommandIDPrefix) else {
            return nil
        }
        return UUID(uuidString: String(id.dropFirst(customCommandIDPrefix.count)))
    }

    static func customCommand(
        _ customCommand: CustomCommand,
        selectionScope: PaletteCommandSelectionScope,
        run: @escaping @MainActor () -> Void
    ) -> PaletteCommand {
        PaletteCommand(
            id: "\(customCommandIDPrefix)\(customCommand.id.uuidString)",
            title: customCommand.name,
            subtitle: customCommand.command,
            keywords: ["custom", "command", "run", "shortcut", customCommand.command],
            shortcut: nil,
            isEnabled: true,
            selectionScope: selectionScope,
            run: run
        )
    }
}

private func closePaneTitle(for session: TerminalSession?) -> String {
    if let session, session.layout.firstDocumentGroup?.selectedTerminal?.id == session.activePaneID {
        return String(localized: "Close Terminal Tab")
    }
    return session?.layout.paneCount == 1 ? String(localized: "Close Workspace") : String(localized: "Close Pane")
}

@MainActor
struct PaletteAppActions {
    let newWorkspace: @MainActor () -> Void
    let newWorkspaceInCurrentDirectory: @MainActor () -> Void
    let newWorkspaceGroup: @MainActor () -> Void
    let newRemoteWorkspaceGroup: @MainActor () -> Void
    let connectViaSSH: @MainActor () -> Void
    let makeThisWorkspaceManaged: @MainActor () -> Void
    let renameWorkspace: @MainActor () -> Void
    let renamePane: @MainActor () -> Void
    let resetPaneTitle: @MainActor () -> Void
    let closeWorkspace: @MainActor () -> Void
    let clearWorkspace: @MainActor () -> Void
    let reopenClosedWorkspace: @MainActor () -> Void
    let reopenRecent: @MainActor (RecentlyClosedWorkspace) -> Void
    let splitRight: @MainActor () -> Void
    let splitDown: @MainActor () -> Void
    let splitLeft: @MainActor () -> Void
    let splitUp: @MainActor () -> Void
    let balanceSplits: @MainActor () -> Void
    let closePane: @MainActor () -> Void
    let restartShell: @MainActor () -> Void
    let find: @MainActor () -> Void
    let scrollbackDump: @MainActor () -> Void
    let browseProjectTranscripts: @MainActor () -> Void
    let openAgentTranscript: @MainActor () -> Void
    let showBranchChanges: @MainActor () -> Void
    let openPullRequest: @MainActor () -> Void
    let openGitHubIssue: @MainActor () -> Void
    let reconnectRemotePane: @MainActor () -> Void
    let setUpRemoteTerminal: @MainActor () -> Void
    let growActivePane: @MainActor () -> Void
    let shrinkActivePane: @MainActor () -> Void
    let previousPane: @MainActor () -> Void
    let nextPane: @MainActor () -> Void
    let previousDocumentTab: @MainActor () -> Void
    let nextDocumentTab: @MainActor () -> Void
    let toggleCompanionTab: @MainActor () -> Void
    let closeDocumentTab: @MainActor () -> Void
    var openTerminalBrowser: @MainActor () -> Void = {}
    var browserSettings: @MainActor () -> Void = {}
    var newShellTab: @MainActor () -> Void = {}
    var newLocalShellTab: @MainActor () -> Void = {}
    let resumeAgentSession: @MainActor () -> Void
    let movePaneUp: @MainActor () -> Void
    let movePaneDown: @MainActor () -> Void
    let movePaneLeft: @MainActor () -> Void
    let movePaneRight: @MainActor () -> Void
    let swapPaneWithNext: @MainActor () -> Void
    let movePaneToNewWorkspace: @MainActor () -> Void
    let returnPaneToSourceWorkspace: @MainActor () -> Void
    let focusPane: @MainActor (Int) -> Void
    let acknowledgeWorkspace: @MainActor () -> Void
    let nextAgentNeedingAttention: @MainActor () -> Void
    let focusPermissionPrompt: @MainActor () -> Void
    let clearAllNotifications: @MainActor () -> Void
    let toggleFloatingPanel: @MainActor () -> Void
    let togglePopUpTerminal: @MainActor () -> Void
    let toggleCommandPalette: @MainActor () -> Void
    let missionControl: @MainActor () -> Void
    let focusSidebar: @MainActor () -> Void
    let toggleSidebarWidth: @MainActor () -> Void
    let toggleSidebarVisibility: @MainActor () -> Void
    let jumpWorkspace: @MainActor (Int) -> Void
    let previousWorkspace: @MainActor () -> Void
    let nextWorkspace: @MainActor () -> Void
    let togglePinWorkspace: @MainActor () -> Void
    let recenterPalette: @MainActor () -> Void
    let openSettings: @MainActor () -> Void
    let reloadGhosttyConfiguration: @MainActor () -> Void
    let openInIDE: @MainActor () -> Void
    let showKeyboardCheatsheet: @MainActor () -> Void
    let setRemoteFileContext: @MainActor () -> Void
    let openMarkdownFile: @MainActor () -> Void
    let viewFiles: @MainActor () -> Void
    let openSessionManager: @MainActor () -> Void
    let saveLayoutPreset: @MainActor () -> Void
    let applyLayoutPreset: @MainActor () -> Void
    let openRecentLink: @MainActor (String, TerminalSession.ID, TerminalPane.ID) -> Void
    let openWorktreeManager: @MainActor () -> Void
    let createWorktree: @MainActor () -> Void
    let openWorktree: @MainActor () -> Void
    let showWelcomeTour: @MainActor () -> Void
}

struct PaletteCommandAvailability {
    var isAnySheetPresented = false
    var isOpenInIDEEnabled = true
    var isSidebarHidden = false
    var isSidebarCommandTargetAvailable = true
    var isWorktreeManagerAvailable = false
    var canBalanceSplits = false
}

@MainActor
enum PaletteCommandRegistry {
    static let reopenRecentIDPrefix = "reopenRecent."
    static let openRecentLinkIDPrefix = "openRecentLink."

    static func commands(
        sessionStore: SessionStore,
        availability: PaletteCommandAvailability,
        actions: PaletteAppActions,
        selectedWorkspaceTitle: String? = nil,
        keyboard: KeyboardConfig = .defaultValue
    ) -> [PaletteCommand] {
        let selected = sessionStore.selectedSession
        let presentedSelectedTitle = selectedWorkspaceTitle ?? selected?.title
        let managedSSHConversionTarget = selected.flatMap {
            sessionStore.managedSSHConversionSuggestion(
                sessionID: $0.id,
                paneID: $0.activePaneID
            )
        }
        let findDocument =
            DocumentSearch.focused(in: NSApp?.mainWindow) == nil
            ? nil : selected?.layout.firstDocumentGroup?.selectedTab
        let selectedPaneIsRemote = selected?.activePane?.executionPlan.remoteTarget != nil
        let selectedHasMultiplePanes = selected?.layout.hasMultiplePanes ?? false
        // Pane titles are independent once a workspace holds two terminals, even if one is a hidden tab.
        let selectedPaneOwnsTitle = (selected?.layout.paneCount ?? 0) > 1
        let selectedHasMultipleDocumentTabs =
            (selected?.layout.firstDocumentGroup?.stripEntries.count ?? 0) > 1
        let selectedHasDocumentTabs = !(selected?.layout.firstDocumentGroup?.entries.isEmpty ?? true)
        let selectedCanViewFiles: Bool = {
            guard let selected, !availability.isAnySheetPresented else { return false }
            if let document = selected.layout.firstDocumentGroup?.selectedTab {
                return document.isEditable
            }
            if selected.layout.firstDocumentGroup?.isBrowserOnly == true {
                return true
            }
            guard let activePane = selected.activePane else { return false }
            return ExecutionContext(plan: activePane.executionPlan)
                .capability(.inspectLocalFilesystem).isAllowed
        }()
        // Scoped to the SELECTED tab, not "any transcript tab in the group":
        // the command stages the selected document's own session, so offering
        // it while a plain Markdown tab is selected would resume something the
        // user is not looking at.
        let selectedTranscriptTab =
            selected?.layout.firstDocumentGroup?.selectedTab
            .flatMap { $0.agentTranscriptIdentity == nil ? nil : $0 }
        let selectedActivePaneIsUserEdited = selected?.activePane?.isTitleUserEdited ?? false
        // Keyboard/VoiceOver route to the reconnect overlay's button, which is
        // pointer-reachable only (the dead surface swallows Tab). Enabled only
        // while the active pane is showing the enabled `.disconnected` overlay —
        // `.reconnecting` is already in flight.
        let selectedActivePaneIsDisconnected: Bool = {
            if case .disconnected = selected?.activePane?.remoteReconnect { return true }
            return false
        }()
        let selectedPaneCount = selected?.layout.visiblePaneCount ?? 0
        let workspaceCount = sessionStore.groups.reduce(0) { count, group in
            count + group.sessions.count
        }
        let hasSelectedSession = selected != nil
        let selectedNeedsAcknowledgement =
            selected.map {
                sessionStore.canMarkWorkspaceSeen(id: $0.id)
            } ?? false
        let activePaneID = selected?.activePaneID
        let selectedSessionID = selected?.id
        let nextSwapPaneID = selected.flatMap(nextPaneIDForSwap(in:))

        var commands = [
            PaletteCommand(
                id: KeyboardShortcutCatalog.newWorkspace.id,
                title: "New Workspace",
                subtitle: nil,
                keywords: ["create", "tab", "session"],
                shortcut: KeyboardShortcutCatalog.newWorkspace,
                isEnabled: true,
                selectionScope: .none,
                run: actions.newWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.newWorkspaceInCurrentDirectory.id,
                title: "New Workspace in Current Directory",
                subtitle: selected?.workingDirectory,
                keywords: ["create", "cwd", "directory", "session"],
                shortcut: KeyboardShortcutCatalog.newWorkspaceInCurrentDirectory,
                isEnabled: hasSelectedSession,
                selectionScope: .pane,
                run: actions.newWorkspaceInCurrentDirectory
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.newWorkspaceGroup.id,
                title: "New Workspace Group",
                subtitle: nil,
                keywords: ["create", "folder", "project"],
                shortcut: KeyboardShortcutCatalog.newWorkspaceGroup,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.newWorkspaceGroup
            ),
            PaletteCommand(
                id: "newRemoteWorkspaceGroup",
                title: "New Remote Workspace Group",
                subtitle: "Every pane SSHes to a host",
                keywords: ["ssh", "remote", "server", "connect"],
                shortcut: nil,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.newRemoteWorkspaceGroup
            ),
            PaletteCommand(
                id: "connectViaSSH",
                title: "Connect via SSH",
                subtitle: "Create a managed SSH workspace",
                keywords: ["ssh", "remote", "server", "connect"],
                shortcut: nil,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .workspace,
                run: actions.connectViaSSH
            ),
            PaletteCommand(
                id: "makeThisWorkspaceManaged",
                title: "Make This Workspace Managed…",
                subtitle: managedSSHConversionTarget?.sshDestination,
                keywords: ["ssh", "remote", "managed", "convert", "reconnect"],
                shortcut: nil,
                isEnabled: managedSSHConversionTarget != nil && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.makeThisWorkspaceManaged
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.renameWorkspace.id,
                title: "Rename Workspace",
                subtitle: presentedSelectedTitle,
                keywords: ["edit", "title", "name"],
                shortcut: KeyboardShortcutCatalog.renameWorkspace,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .workspace,
                run: actions.renameWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.renamePane.id,
                title: "Rename Pane",
                subtitle: selected?.activePane?.title,
                keywords: ["edit", "pane", "title", "name"],
                shortcut: KeyboardShortcutCatalog.renamePane,
                isEnabled: selectedPaneOwnsTitle && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.renamePane
            ),
            PaletteCommand(
                id: "resetPaneTitle",
                title: "Reset Pane Title",
                subtitle: selected?.activePane?.title,
                keywords: ["pane", "title", "reset", "terminal", "unpin", "clear"],
                shortcut: nil,
                // Only when the active pane carries a user-pinned title — the
                // keyboard/VoiceOver path to un-pin (a11y); inline edit +
                // context menu are pointer-only.
                isEnabled: selectedPaneOwnsTitle && selectedActivePaneIsUserEdited,
                selectionScope: .pane,
                run: actions.resetPaneTitle
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.closeWorkspace.id,
                title: "Close Workspace",
                subtitle: presentedSelectedTitle,
                keywords: ["remove", "session"],
                shortcut: KeyboardShortcutCatalog.closeWorkspace,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .workspace,
                run: actions.closeWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.clearWorkspace.id,
                title: "Clear Workspace",
                subtitle: presentedSelectedTitle,
                keywords: ["remove", "permanent", "delete", "forget"],
                shortcut: KeyboardShortcutCatalog.clearWorkspace,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .workspace,
                run: actions.clearWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.reopenClosedWorkspace.id,
                title: "Reopen Closed Workspace",
                subtitle: "Kept for 24 hours",
                keywords: ["restore", "recent", "undo"],
                shortcut: KeyboardShortcutCatalog.reopenClosedWorkspace,
                isEnabled: sessionStore.canReopenClosedWorkspace,
                selectionScope: .none,
                run: actions.reopenClosedWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.splitRight.id,
                title: "Split Right",
                subtitle: nil,
                keywords: ["divide", "vertical", "pane"],
                shortcut: KeyboardShortcutCatalog.splitRight,
                isEnabled: hasSelectedSession,
                selectionScope: .pane,
                run: actions.splitRight
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.splitDown.id,
                title: "Split Down",
                subtitle: nil,
                keywords: ["divide", "horizontal", "pane"],
                shortcut: KeyboardShortcutCatalog.splitDown,
                isEnabled: hasSelectedSession,
                selectionScope: .pane,
                run: actions.splitDown
            ),
            PaletteCommand(
                id: "splitLeft",
                title: String(localized: "Split Left", comment: "Command palette action to split to the left of the selected pane."),
                subtitle: nil,
                keywords: ["divide", "vertical", "pane"],
                shortcut: nil,
                isEnabled: hasSelectedSession,
                selectionScope: .pane,
                run: actions.splitLeft
            ),
            PaletteCommand(
                id: "splitUp",
                title: String(localized: "Split Up", comment: "Command palette action to split above the selected pane."),
                subtitle: nil,
                keywords: ["divide", "horizontal", "pane"],
                shortcut: nil,
                isEnabled: hasSelectedSession,
                selectionScope: .pane,
                run: actions.splitUp
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.balanceSplits.id,
                title: String(localized: "Balance Splits"),
                subtitle: nil,
                keywords: ["equal", "size", "resize", "pane", "layout"],
                shortcut: KeyboardShortcutCatalog.balanceSplits,
                isEnabled: availability.canBalanceSplits,
                selectionScope: .workspace,
                run: actions.balanceSplits
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.closePane.id,
                // actions.closePane routes single-pane sessions through
                // closeWorkspace(_:) (mirrors closeActivePane()'s App-menu
                // conditional), so the palette title has to match.
                // Like every row here, the title snapshots at
                // palette-open (see the daemon-row snapshot comment in
                // AwesoMuxApp); a layout change while the palette floats can
                // stale it until the next summon. Live retitling needs
                // render-time recompute in PalettePresenter — do that if the
                // window bites for real.
                title: closePaneTitle(for: selected),
                subtitle: nil,
                keywords: ["remove", "terminal"],
                shortcut: KeyboardShortcutCatalog.closePane,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.closePane
            ),
            PaletteCommand(
                id: "restartShell",
                title: "Restart Shell",
                subtitle: selected?.activePane?.title,
                // Explicit command replacement for the old single-pane ⌘W
                // silent recycle (ADR-0002 amendment) — recycles the active
                // pane's shell in place. Not gated on isSinglePane: recycling
                // the active pane works the same for a multi-pane session.
                keywords: ["restart", "shell", "recycle", "fresh", "reset"],
                shortcut: nil,
                isEnabled: hasSelectedSession && selected?.activePane?.isBrowser != true && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.restartShell
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.find.id,
                title: "Find in Pane",
                subtitle: findDocument?.title ?? selected?.activePane?.title,
                keywords: ["search", "terminal", "scrollback", "document", "transcript"],
                shortcut: KeyboardShortcutCatalog.find,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: findDocument == nil ? .pane : .documentTab,
                run: actions.find
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.scrollbackDump.id,
                title: "Show Scrollback",
                subtitle: selected?.activePane?.title,
                keywords: ["search", "terminal", "copy", "dump"],
                shortcut: KeyboardShortcutCatalog.scrollbackDump,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.scrollbackDump
            ),
            PaletteCommand(
                id: "browseProjectTranscripts",
                title: String(
                    localized: "Browse Project Transcripts",
                    comment: "Heading of the current-project agent transcript browser"
                ),
                subtitle: selected?.activePane?.workingDirectory,
                keywords: ["agent", "transcript", "project", "history", "claude", "codex"],
                shortcut: nil,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.browseProjectTranscripts
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.openAgentTranscript.id,
                title: "Open Agent Transcript",
                subtitle: selected?.activePane?.title,
                keywords: ["agent", "transcript", "session", "history", "log", "resume", "review", "claude", "codex", "pi"],
                shortcut: KeyboardShortcutCatalog.openAgentTranscript,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.openAgentTranscript
            ),
            PaletteCommand(
                // Stable raw id, and no shortcut: same posture as Reconnect
                // Remote Pane below. The chord space that reads as "changes"
                // is taken, and a command whose cost is a subprocess does not
                // want to be one keystroke away from a repeat.
                id: "showBranchChanges",
                title: "Show Branch Changes",
                subtitle: selected?.activePane?.title,
                keywords: ["git", "diff", "branch", "changes", "review", "compare"],
                shortcut: nil,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.showBranchChanges
            ),
            PaletteCommand(
                id: "openPullRequest",
                title: String(localized: "Open Pull Request", comment: "Command to open the connected pull request for the current branch"),
                subtitle: selected?.activePane?.title,
                keywords: ["github", "pr", "review", "checks", "discussion"],
                shortcut: nil,
                isEnabled: selected?.activePane != nil && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.openPullRequest
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.openGitHubIssueID,
                title: KeyboardShortcutCatalog.openGitHubIssueTitle,
                subtitle: selected?.activePane?.title,
                keywords: ["github", "issue", "discussion"],
                shortcut: nil,
                isEnabled: selected?.activePane != nil && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.openGitHubIssue
            ),
            PaletteCommand(
                id: "reconnectRemotePane",
                title: "Reconnect Remote Pane",
                subtitle: selected?.activePane?.title,
                keywords: ["remote", "ssh", "reconnect", "disconnected", "retry"],
                shortcut: nil,
                isEnabled: selectedActivePaneIsDisconnected,
                selectionScope: .pane,
                run: actions.reconnectRemotePane
            ),
            PaletteCommand(
                id: "setUpRemoteTerminal",
                title: String(
                    localized: "Set Up Ghostty Terminal on Remote Host…",
                    comment: "Command that offers to install the xterm-ghostty terminal definition on the active pane's SSH host"
                ),
                subtitle: selected?.activePane?.executionPlan.remoteTarget?.sshDestination,
                keywords: ["ssh", "remote", "terminfo", "xterm-ghostty", "term", "colors"],
                shortcut: nil,
                isEnabled: selectedPaneIsRemote
                    && AmxBackend.hasTerminalSetupHelper,
                selectionScope: .pane,
                run: actions.setUpRemoteTerminal
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.growActivePane.id,
                title: "Grow Active Pane",
                subtitle: nil,
                keywords: ["resize", "larger"],
                shortcut: KeyboardShortcutCatalog.growActivePane,
                isEnabled: selectedHasMultiplePanes,
                selectionScope: .pane,
                run: actions.growActivePane
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.shrinkActivePane.id,
                title: "Shrink Active Pane",
                subtitle: nil,
                keywords: ["resize", "smaller"],
                shortcut: KeyboardShortcutCatalog.shrinkActivePane,
                isEnabled: selectedHasMultiplePanes,
                selectionScope: .pane,
                run: actions.shrinkActivePane
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.previousPane.id,
                title: "Previous Pane",
                subtitle: nil,
                keywords: ["focus", "terminal"],
                shortcut: KeyboardShortcutCatalog.previousPane,
                isEnabled: selectedHasMultiplePanes,
                selectionScope: .pane,
                run: actions.previousPane
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.nextPane.id,
                title: "Next Pane",
                subtitle: nil,
                keywords: ["focus", "terminal"],
                shortcut: KeyboardShortcutCatalog.nextPane,
                isEnabled: selectedHasMultiplePanes,
                selectionScope: .pane,
                run: actions.nextPane
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.openTerminalBrowser.id,
                title: KeyboardShortcutCatalog.openTerminalBrowser.action,
                subtitle: nil,
                keywords: ["browser", "terminal", "tab"],
                shortcut: KeyboardShortcutCatalog.openTerminalBrowser,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.openTerminalBrowser
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.browserSettingsID,
                title: KeyboardShortcutCatalog.browserSettingsTitle,
                subtitle: nil,
                keywords: ["browser", "settings"],
                shortcut: nil,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.browserSettings
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.newShellTab.id,
                title: selectedPaneIsRemote
                    ? String(localized: "New Remote Terminal", comment: "Command that opens a shell tab on the active pane's SSH host.")
                    : KeyboardShortcutCatalog.newShellTab.action,
                subtitle: nil,
                keywords: ["shell", "terminal", "tab"],
                shortcut: KeyboardShortcutCatalog.newShellTab,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.newShellTab
            ),
            PaletteCommand(
                id: "newLocalShellTab",
                title: String(localized: "New Local Terminal", comment: "Command that opens a shell tab on this Mac from an SSH pane."),
                subtitle: nil,
                keywords: ["shell", "terminal", "tab"],
                shortcut: nil,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                isContextuallyAvailable: selectedPaneIsRemote,
                selectionScope: .pane,
                run: actions.newLocalShellTab
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.previousDocumentTab.id,
                title: String(localized: "Previous Tab"),
                subtitle: nil,
                keywords: ["document", "markdown", "tab", "switch"],
                shortcut: KeyboardShortcutCatalog.previousDocumentTab,
                isEnabled: selectedHasMultipleDocumentTabs,
                selectionScope: .documentTab,
                run: actions.previousDocumentTab
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.nextDocumentTab.id,
                title: String(localized: "Next Tab"),
                subtitle: nil,
                keywords: ["document", "markdown", "tab", "switch"],
                shortcut: KeyboardShortcutCatalog.nextDocumentTab,
                isEnabled: selectedHasMultipleDocumentTabs,
                selectionScope: .documentTab,
                run: actions.nextDocumentTab
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.toggleCompanionTabID,
                title: KeyboardShortcutCatalog.companionTabTitle(
                    isCompanion: selected?.layout.firstDocumentGroup?.companion != nil
                ),
                subtitle: nil,
                keywords: ["tab", "split"],
                shortcut: nil,
                isEnabled: !availability.isAnySheetPresented
                    && (selected?.layout.firstDocumentGroup?.companion != nil
                        || selected?.layout.firstDocumentGroup?.tabToShowSideBySide != nil),
                selectionScope: .documentTab,
                run: actions.toggleCompanionTab
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.closeDocumentTab.id,
                title: String(localized: "Close Tab"),
                subtitle: selected?.layout.firstDocumentGroup?.selectedTab?.title,
                keywords: ["document", "markdown", "tab"],
                shortcut: KeyboardShortcutCatalog.closeDocumentTab,
                isEnabled: selectedHasDocumentTabs,
                selectionScope: .documentTab,
                run: actions.closeDocumentTab
            ),
            PaletteCommand(
                id: "viewFiles",
                title: String(
                    localized: "View Files",
                    comment: "Command palette action that opens the Markdown file browser"
                ),
                subtitle: nil,
                keywords: ["files", "markdown", "browse", "folder"],
                shortcut: nil,
                isEnabled: selectedCanViewFiles,
                selectionScope: .pane,
                run: actions.viewFiles
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.resumeAgentSession.id,
                title: "Resume Agent Session",
                subtitle: selectedTranscriptTab?.title,
                keywords: ["agent", "transcript", "resume", "session", "claude", "codex", "pi"],
                shortcut: KeyboardShortcutCatalog.resumeAgentSession,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                // The menu keeps its broader gate to consume the shortcut.
                isContextuallyAvailable: selectedTranscriptTab != nil,
                selectionScope: .documentTab,
                run: actions.resumeAgentSession
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.movePaneUp.id,
                title: "Move Pane Up",
                subtitle: nil,
                keywords: ["rearrange", "terminal"],
                shortcut: KeyboardShortcutCatalog.movePaneUp,
                isEnabled: canMoveActivePane(
                    id: activePaneID,
                    toWorkspaceEdge: .up,
                    in: selectedSessionID,
                    sessionStore: sessionStore
                ),
                selectionScope: .pane,
                run: actions.movePaneUp
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.movePaneDown.id,
                title: "Move Pane Down",
                subtitle: nil,
                keywords: ["rearrange", "terminal"],
                shortcut: KeyboardShortcutCatalog.movePaneDown,
                isEnabled: canMoveActivePane(
                    id: activePaneID,
                    toWorkspaceEdge: .down,
                    in: selectedSessionID,
                    sessionStore: sessionStore
                ),
                selectionScope: .pane,
                run: actions.movePaneDown
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.movePaneLeft.id,
                title: "Move Pane Left",
                subtitle: nil,
                keywords: ["rearrange", "terminal"],
                shortcut: KeyboardShortcutCatalog.movePaneLeft,
                isEnabled: canMoveActivePane(
                    id: activePaneID,
                    toWorkspaceEdge: .left,
                    in: selectedSessionID,
                    sessionStore: sessionStore
                ),
                selectionScope: .pane,
                run: actions.movePaneLeft
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.movePaneRight.id,
                title: "Move Pane Right",
                subtitle: nil,
                keywords: ["rearrange", "terminal"],
                shortcut: KeyboardShortcutCatalog.movePaneRight,
                isEnabled: canMoveActivePane(
                    id: activePaneID,
                    toWorkspaceEdge: .right,
                    in: selectedSessionID,
                    sessionStore: sessionStore
                ),
                selectionScope: .pane,
                run: actions.movePaneRight
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.swapPaneWithNext.id,
                title: "Swap Pane With Next",
                subtitle: nil,
                keywords: ["rearrange", "terminal"],
                shortcut: KeyboardShortcutCatalog.swapPaneWithNext,
                isEnabled: canSwapActivePane(
                    id: activePaneID,
                    with: nextSwapPaneID,
                    in: selectedSessionID,
                    sessionStore: sessionStore
                ),
                selectionScope: .pane,
                run: actions.swapPaneWithNext
            ),
            PaletteCommand(
                id: "movePaneToNewWorkspace",
                title: "Move Pane to New Workspace",
                subtitle: nil,
                keywords: ["promote", "split", "workspace", "detach"],
                // Chordless: no `KeyboardShortcutCatalog` entry exists to bind,
                // and `KeyBinding` cannot represent the absence of one.
                shortcut: nil,
                isEnabled: canMovePaneToNewWorkspace(
                    id: activePaneID,
                    in: selectedSessionID,
                    sessionStore: sessionStore
                ),
                selectionScope: .pane,
                run: actions.movePaneToNewWorkspace
            ),
            PaletteCommand(
                id: "returnPaneToSourceWorkspace",
                title: "Return Pane to Source Workspace",
                subtitle: nil,
                keywords: ["demote", "undo", "workspace", "split"],
                shortcut: nil,
                isEnabled: canReturnPaneToSourceWorkspace(
                    in: selectedSessionID,
                    sessionStore: sessionStore
                ),
                selectionScope: .workspace,
                run: actions.returnPaneToSourceWorkspace
            ),
        ]

        commands.append(
            contentsOf: KeyboardShortcutCatalog.focusPaneBindings.enumerated().map { offset, binding in
                let paneIndex = offset + 1
                return PaletteCommand(
                    id: binding.id,
                    title: binding.action,
                    subtitle: nil,
                    keywords: ["pane", "terminal", "focus", "\(paneIndex)"],
                    shortcut: binding,
                    // Gate on the pane count alone, exactly as the Pane menu
                    // does. A `> 1` guard here would disable "Focus Pane 1" in
                    // a single-pane workspace while the menu row for the same
                    // command is enabled.
                    isEnabled: paneIndex <= selectedPaneCount,
                    selectionScope: .workspace,
                    run: { actions.focusPane(paneIndex) }
                )
            })

        commands.append(contentsOf: [
            PaletteCommand(
                id: KeyboardShortcutCatalog.nextAgentNeedingAttention.id,
                title: String(localized: "Next Agent Needing Me", comment: "Navigate to the next actionable agent pane"),
                subtitle: nil,
                keywords: ["agent", "attention", "waiting", "permission", "question", "next"],
                shortcut: KeyboardShortcutCatalog.nextAgentNeedingAttention,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.nextAgentNeedingAttention
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.acknowledgeWorkspace.id,
                title: String(localized: "Mark Workspace as Seen", comment: "Clear workspace notifications without approving requests"),
                subtitle: nil,
                keywords: ["mark", "read", "clear", "notification"],
                shortcut: KeyboardShortcutCatalog.acknowledgeWorkspace,
                isEnabled: selectedNeedsAcknowledgement,
                selectionScope: .workspace,
                run: actions.acknowledgeWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.focusPermissionPrompt.id,
                title: "Focus Permission Prompt",
                subtitle: selected?.activePane?.title,
                keywords: ["permission", "allow", "deny", "remote", "agent", "prompt", "authorize"],
                shortcut: KeyboardShortcutCatalog.focusPermissionPrompt,
                // Always offered when a session is selected: the registry can't
                // see per-attach coordinators, so the command no-ops when no
                // prompt is active rather than gating on prompt presence here.
                isEnabled: hasSelectedSession,
                selectionScope: .workspace,
                run: actions.focusPermissionPrompt
            ),
            PaletteCommand(
                id: "clearAllNotifications",
                title: "Clear All Notifications",
                subtitle: nil,
                keywords: ["acknowledge", "mark", "read"],
                shortcut: nil,
                isEnabled: sessionStore.hasAttentionToDismiss,
                selectionScope: .none,
                run: actions.clearAllNotifications
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.toggleFloatingPanel.id,
                title: "Toggle Floating Panel",
                subtitle: nil,
                keywords: ["shell", "quick", "terminal"],
                shortcut: KeyboardShortcutCatalog.toggleFloatingPanel,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .workspace,
                run: actions.toggleFloatingPanel
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.togglePopUpTerminal.id,
                title: "Toggle Terminal Companion",
                subtitle: "Terminal companion across workspaces",
                keywords: ["shell", "global", "terminal", "popup", "pocket"],
                shortcut: KeyboardShortcutCatalog.togglePopUpTerminal,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.togglePopUpTerminal
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.toggleCommandPalette.id,
                title: "Command Palette",
                subtitle: nil,
                keywords: ["search", "actions", "commands"],
                shortcut: KeyboardShortcutCatalog.toggleCommandPalette,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.toggleCommandPalette
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.missionControl.id,
                title: String(localized: "Mission Control"),
                subtitle: String(localized: "Browse workspaces and focus a pane"),
                keywords: ["overview", "grid", "workspace", "pane", "split", "attention"],
                shortcut: KeyboardShortcutCatalog.missionControl,
                isEnabled: workspaceCount > 0 && !availability.isAnySheetPresented
                    && availability.isSidebarCommandTargetAvailable,
                selectionScope: .none,
                run: actions.missionControl
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.focusSidebar.id,
                title: "Focus Sidebar",
                subtitle: nil,
                keywords: ["search", "workspaces", "sessions"],
                shortcut: KeyboardShortcutCatalog.focusSidebar,
                isEnabled: !availability.isAnySheetPresented
                    && availability.isSidebarCommandTargetAvailable,
                selectionScope: .none,
                run: actions.focusSidebar
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.toggleSidebarWidth.id,
                title: "Collapse/Expand Sidebar",
                subtitle: nil,
                keywords: ["toggle", "rail", "workspace list"],
                shortcut: KeyboardShortcutCatalog.toggleSidebarWidth,
                isEnabled: !availability.isAnySheetPresented
                    && availability.isSidebarCommandTargetAvailable,
                selectionScope: .none,
                run: actions.toggleSidebarWidth
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.toggleSidebarVisibility.id,
                title: SidebarVisibilityActionTitle.resolve(isHidden: availability.isSidebarHidden),
                subtitle: nil,
                keywords: ["toggle", "hide", "show", "workspace list"],
                shortcut: KeyboardShortcutCatalog.toggleSidebarVisibility,
                isEnabled: !availability.isAnySheetPresented
                    && availability.isSidebarCommandTargetAvailable,
                selectionScope: .none,
                run: actions.toggleSidebarVisibility
            ),
        ])

        commands.append(
            contentsOf: KeyboardShortcutCatalog.jumpWorkspaces.enumerated().map { offset, binding in
                let workspaceIndex = offset + 1
                return PaletteCommand(
                    id: binding.id,
                    title: binding.action,
                    subtitle: nil,
                    keywords: ["workspace", "session", "jump", "\(workspaceIndex)"],
                    shortcut: binding,
                    isEnabled: !availability.isAnySheetPresented && offset < workspaceCount,
                    selectionScope: .none,
                    run: { actions.jumpWorkspace(offset) }
                )
            })

        commands.append(contentsOf: [
            PaletteCommand(
                id: KeyboardShortcutCatalog.previousWorkspace.id,
                title: "Previous Workspace",
                subtitle: nil,
                keywords: ["session", "back"],
                shortcut: KeyboardShortcutCatalog.previousWorkspace,
                isEnabled: workspaceCount > 1,
                selectionScope: .workspace,
                run: actions.previousWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.nextWorkspace.id,
                title: "Next Workspace",
                subtitle: nil,
                keywords: ["session", "forward"],
                shortcut: KeyboardShortcutCatalog.nextWorkspace,
                isEnabled: workspaceCount > 1,
                selectionScope: .workspace,
                run: actions.nextWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.togglePinWorkspace.id,
                title: KeyboardShortcutCatalog.togglePinWorkspace.action,
                subtitle: presentedSelectedTitle,
                keywords: ["pin", "unpin", "favorite", "sidebar"],
                shortcut: KeyboardShortcutCatalog.togglePinWorkspace,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .workspace,
                run: actions.togglePinWorkspace
            ),
            PaletteCommand(
                id: "recenterPalette",
                title: "Reset Palette Position",
                subtitle: nil,
                keywords: ["center", "recenter", "move", "position", "palette"],
                shortcut: nil,
                isEnabled: true,
                selectionScope: .none,
                run: actions.recenterPalette
            ),
            PaletteCommand(
                id: "openSettings",
                title: "Open Settings",
                subtitle: nil,
                keywords: ["preferences", "configuration"],
                shortcut: nil,
                isEnabled: true,
                selectionScope: .none,
                run: actions.openSettings
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.reloadGhosttyConfiguration.id,
                title: KeyboardShortcutCatalog.reloadGhosttyConfiguration.action,
                subtitle: nil,
                keywords: ["reload", "ghostty", "configuration", "settings", "refresh"],
                shortcut: KeyboardShortcutCatalog.reloadGhosttyConfiguration,
                isEnabled: true,
                selectionScope: .none,
                run: actions.reloadGhosttyConfiguration
            ),
            PaletteCommand(
                id: "showWelcomeTour",
                title: "Show Welcome Tour",
                subtitle: nil,
                keywords: ["onboarding", "help", "intro", "dave"],
                shortcut: nil,
                isEnabled: true,
                selectionScope: .none,
                run: actions.showWelcomeTour
            ),
            PaletteCommand(
                id: "openInIDE",
                title: "Open in IDE…",
                subtitle: selected?.activePane?.title,
                keywords: ["open", "ide", "editor", "project", "worktree"],
                shortcut: nil,
                isEnabled: hasSelectedSession
                    && !availability.isAnySheetPresented
                    && availability.isOpenInIDEEnabled
                    && selected.map(IDEOpenTarget.isEligible(session:)) == true,
                selectionScope: .pane,
                run: actions.openInIDE
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.showKeyboardCheatsheet.id,
                title: "Keyboard Shortcuts",
                subtitle: nil,
                keywords: ["cheatsheet", "help", "keys"],
                shortcut: KeyboardShortcutCatalog.showKeyboardCheatsheet,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.showKeyboardCheatsheet
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.setRemoteFileContextID,
                title: String(localized: "Set Remote File Context…", comment: "Command to configure the active pane remote file context"),
                subtitle: nil,
                keywords: ["ssh", "remote", "markdown", "file", "context", "alias"],
                shortcut: nil,
                isEnabled: selected?.activePane?.executionPlan == .local && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.setRemoteFileContext
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.openMarkdownFile.id,
                title: "Open Markdown File…",
                subtitle: nil,
                keywords: ["document", "markdown", "viewer", "open", "pane", "remote"],
                shortcut: KeyboardShortcutCatalog.openMarkdownFile,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.openMarkdownFile
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.sessionManager.id,
                title: "Open Session Manager",
                subtitle: nil,
                keywords: ["background", "sessions", "daemons", "bridges", "detached"],
                shortcut: KeyboardShortcutCatalog.sessionManager,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.openSessionManager
            ),
            PaletteCommand(
                id: "saveLayoutPreset",
                title: "Save Layout as Preset…",
                subtitle: nil,
                keywords: ["layout", "preset", "split", "save", "template"],
                shortcut: nil,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.saveLayoutPreset
            ),
            PaletteCommand(
                id: "applyLayoutPreset",
                title: "Apply Layout Preset…",
                subtitle: nil,
                keywords: ["layout", "preset", "split", "apply", "template"],
                shortcut: nil,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.applyLayoutPreset
            ),
            PaletteCommand(
                id: "createWorktree",
                title: String(
                    localized: "Create Worktree…",
                    comment: "Command palette action that opens Worktree Manager for worktree creation."
                ),
                subtitle: nil,
                keywords: ["git", "worktree", "branch", "create"],
                shortcut: nil,
                isEnabled: availability.isWorktreeManagerAvailable,
                selectionScope: .none,
                run: actions.createWorktree
            ),
            PaletteCommand(
                id: "openWorktree",
                title: String(
                    localized: "Open Worktree…",
                    comment: "Command palette action that opens Worktree Manager for worktree selection."
                ),
                subtitle: nil,
                keywords: ["git", "worktree", "open", "select"],
                shortcut: nil,
                isEnabled: availability.isWorktreeManagerAvailable,
                selectionScope: .none,
                run: actions.openWorktree
            ),
            PaletteCommand(
                id: "manageWorktrees",
                title: String(
                    localized: "Manage Worktrees…",
                    comment: "Command palette action that opens Worktree Manager."
                ),
                subtitle: nil,
                keywords: ["git", "worktree", "manage", "list"],
                shortcut: nil,
                isEnabled: availability.isWorktreeManagerAvailable,
                selectionScope: .none,
                run: actions.openWorktreeManager
            ),
        ])

        // One targeted-reopen command per recently-closed entry (INT-282) —
        // the palette twin of the Dock "Recent Workspaces" submenu. Dot id
        // matches the `daemonJump.` / `customCommand.` precedent; at most one
        // reopen entry per sessionID (drain before restore).
        commands.append(
            contentsOf: sessionStore.recentWorkspaces(
                limit: SessionStore.maxRecentlyClosed
            ).map { entry in
                PaletteCommand(
                    id: "\(reopenRecentIDPrefix)\(entry.sessionID.uuidString)",
                    title: "Reopen: \(DockRecentWorkspaceMenu.displayTitle(for: entry))",
                    // Relative close time so same-titled entries (two "scratch"
                    // workspaces) stay distinguishable in the list.
                    subtitle: "Closed \(entry.closedAt.formatted(.relative(presentation: .named)))",
                    keywords: ["restore", "recent", "reopen", "closed"],
                    shortcut: nil,
                    isEnabled: true,
                    selectionScope: .none,
                    run: { actions.reopenRecent(entry) }
                )
            })

        if let selected, let activePane = selected.activePane {
            let sessionID = selected.id
            let paneID = activePane.id
            commands.append(
                contentsOf: activePane.recentLinks.values.map { value in
                    let presentation = recentLinkPresentation(for: value)
                    return PaletteCommand(
                        id: "\(openRecentLinkIDPrefix)\(stableDigest(of: value, paneID: paneID))",
                        title: String(
                            localized: "Open Recent Link",
                            comment: "Command palette action for opening a link detected in a terminal pane"
                        ),
                        subtitle: presentation.preview,
                        keywords: ["link", "url", "open", "recent"] + presentation.keywords,
                        shortcut: nil,
                        isEnabled: true,
                        selectionScope: .pane,
                        run: { actions.openRecentLink(value, sessionID, paneID) }
                    )
                })
        }

        return commands.filter(\.isContextuallyAvailable).map { command in
            guard let shortcut = command.shortcut else { return command }
            return PaletteCommand(
                id: command.id,
                title: command.title,
                subtitle: command.subtitle,
                keywords: command.keywords,
                shortcut: KeyboardShortcutCatalog.resolved(shortcut, keyboard: keyboard),
                isEnabled: command.isEnabled,
                isContextuallyAvailable: command.isContextuallyAvailable,
                selectionScope: command.selectionScope,
                run: command.run
            )
        }
    }

    static func command(id: PaletteCommand.ID, in commands: [PaletteCommand]) -> PaletteCommand? {
        commands.first { $0.id == id }
    }

    private static func stableDigest(of value: String, paneID: TerminalPane.ID) -> String {
        var digest: UInt64 = 14_695_981_039_346_656_037
        for byte in paneID.uuidString.utf8 {
            digest = (digest ^ UInt64(byte)) &* 1_099_511_628_211
        }
        digest = (digest ^ 0xFF) &* 1_099_511_628_211
        for byte in value.utf8 {
            digest = (digest ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return String(digest, radix: 16)
    }

    private static func recentLinkPresentation(for value: String) -> (preview: String, keywords: [String]) {
        let fallback = String(
            localized: "Detected terminal link",
            comment: "Privacy-preserving preview for an unrecognized terminal link"
        )
        if let documentPath = MarkdownLinkIntercept.relativeDocumentCandidatePath(value) {
            let trailingPath = documentPath.split(separator: "/", omittingEmptySubsequences: true)
                .suffix(1)
                .joined(separator: "/")
            return (boundedSafePreview(trailingPath), [])
        }
        guard let components = URLComponents(string: value) else {
            return (boundedSafePreview(fallback), [])
        }

        switch components.scheme?.lowercased() {
        case "http", "https":
            guard let host = components.host, !host.isEmpty else {
                return (boundedSafePreview(fallback), [])
            }
            let safeHost = boundedSafePreview(host)
            return (
                boundedSafePreview(host + components.percentEncodedPath),
                safeHost.isEmpty ? [] : [safeHost]
            )
        case "mailto":
            return (
                boundedSafePreview(
                    String(
                        localized: "Email link",
                        comment: "Privacy-preserving preview for a detected email link"
                    )),
                []
            )
        case nil:
            let redactedValue = value.prefix { $0 != "?" && $0 != "#" }
            let pathComponents = redactedValue.split(separator: "/", omittingEmptySubsequences: true)
            let trailingPath = pathComponents.suffix(1).joined(separator: "/")
            let preview = boundedSafePreview(trailingPath.isEmpty ? String(redactedValue) : trailingPath)
            return (preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : preview, [])
        default:
            return (boundedSafePreview(fallback), [])
        }
    }

    /// Removes unsafe alert-body scalars and limits the preview to 72 characters.
    private static func boundedSafePreview(_ value: String) -> String {
        let safeScalars = value.unicodeScalars.filter {
            !UnicodeHygiene.isUnsafeAlertBodyScalar($0)
        }
        return String(String.UnicodeScalarView(safeScalars).prefix(72))
    }

    private static func canMoveActivePane(
        id paneID: TerminalPane.ID?,
        toWorkspaceEdge edge: PaneMoveEdge,
        in sessionID: TerminalSession.ID?,
        sessionStore: SessionStore
    ) -> Bool {
        guard let paneID, let sessionID else {
            return false
        }
        return sessionStore.canMovePane(
            id: paneID,
            toWorkspaceEdge: edge,
            in: sessionID
        )
    }

    private static func canMovePaneToNewWorkspace(
        id paneID: TerminalPane.ID?,
        in sessionID: TerminalSession.ID?,
        sessionStore: SessionStore
    ) -> Bool {
        guard let paneID, let sessionID else {
            return false
        }
        return sessionStore.canMovePaneToNewWorkspace(id: paneID, in: sessionID)
    }

    private static func canReturnPaneToSourceWorkspace(
        in sessionID: TerminalSession.ID?,
        sessionStore: SessionStore
    ) -> Bool {
        guard let sessionID else {
            return false
        }
        return sessionStore.canReturnPaneToSourceWorkspace(sessionID: sessionID)
    }

    private static func canSwapActivePane(
        id paneID: TerminalPane.ID?,
        with nextPaneID: TerminalPane.ID?,
        in sessionID: TerminalSession.ID?,
        sessionStore: SessionStore
    ) -> Bool {
        guard let paneID, let nextPaneID, let sessionID else {
            return false
        }
        return sessionStore.canSwapPanes(
            firstID: paneID,
            secondID: nextPaneID,
            in: sessionID
        )
    }

    private static func nextPaneIDForSwap(in session: TerminalSession) -> TerminalPane.ID? {
        let paneIDs = session.layout.splitTreePaneIDs
        guard paneIDs.count > 1,
            let activeIndex = paneIDs.firstIndex(of: session.activePaneID)
        else {
            return nil
        }
        return paneIDs[(activeIndex + 1) % paneIDs.count]
    }
}
