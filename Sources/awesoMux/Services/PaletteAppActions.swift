import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import UnicodeHygiene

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
