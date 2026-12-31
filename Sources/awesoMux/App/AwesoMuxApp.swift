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

/// Must run before `GhosttyRuntime.initialize()` (which snapshots the
/// process environment into libghostty's app config) and before any other
/// reader of `getenv` for these keys. `unsetenv`/`setenv` are not thread-safe
/// on macOS; this call site relies on running pre-runtime in `AwesoMuxApp.init`
/// (the first statement, before any background work has started). Keep it first.
private func sanitizeInheritedTerminalContextFromProcessEnvironment() {
    for key in TerminalAppearancePreferences.inheritedTerminalContextKeys {
        unsetenv(key)
    }
    for key in AgentRuntimeEnvironmentKey.paneScopedKeys {
        unsetenv(key)
    }
    // Compact-terminal spawn markers describe the parent's surface, not fresh panes.
    // Keep them out of `inheritedTerminalContextKeys`: that list is also stripped
    // from each surface's merge dict and would erase deliberately injected markers.
    unsetenv(FloatingPanelStoreFactory.spawnEnvironmentKey)
    unsetenv(CompactTerminalKind.spawnEnvironmentKey)
    // When a coding agent launches awesoMux, its tool-call environment describes
    // that agent run, not the user, and pane daemons keep it for the life of
    // each session. Codex sets NO_COLOR for its own output (colorless Claude
    // Code in every pane) and CODEX_CI/CODEX_THREAD_ID make a `codex` started in
    // a pane think it is a nested CI tool call. ELECTRON_RUN_AS_NODE comes from
    // Electron agent hosts and makes Electron CLIs such as `code` run as plain
    // Node. Other CODEX_* keys (CODEX_HOME, CODEX_API_KEY, ...) are user
    // configuration, so only these run-scoped keys are removed.
    let environment = ProcessInfo.processInfo.environment
    if ["CODEX_SANDBOX", "CODEX_THREAD_ID", "CODEX_CI", "CODEX_SESSION_ID", "CODEX_TOOL_CALL_ID"].contains(where: { environment[$0] != nil }
    ) {
        unsetenv("NO_COLOR")
    }
    let agentRunKeys = [
        "CODEX_CI", "CODEX_SANDBOX", "CODEX_SANDBOX_NETWORK_DISABLED", "CODEX_THREAD_ID",
        "CODEX_SESSION_ID", "CODEX_TOOL_CALL_ID", "CODEX_VERSION",
        "CODEX_INTERNAL_ORIGINATOR_OVERRIDE", "CODEX_COMPANION_SESSION_ID",
        "CLAUDE_AGENT_SDK_VERSION", "ELECTRON_RUN_AS_NODE",
    ]
    for key in agentRunKeys {
        unsetenv(key)
    }
    // libghostty trusts inherited GHOSTTY_RESOURCES_DIR before bundle detection
    // (see vendor/ghostty os/resourcesdir.zig). Parent resources can suppress our
    // OSC 133 shell integration, leaving `cursorIsAtPrompt` false and causing
    // quit confirmation on every shell. Remove the parent's terminal context.
    //
    // ZMX_*/AMX_* describe the parent's daemon world. Leaking its ZMX_DIR or
    // AMX_STATUS_TOKEN could let a dev pane operate on production daemons or
    // inherit another pane's status-forgery guard. Bridge attaches pin their own
    // ZMX_DIR/ZMX_DIR_MODE. AWESOMUX_PROFILE is launcher input; the app resolves
    // its profile from the bundle id and must not forward an inherited value.
    for key in ProcessInfo.processInfo.environment.keys
    where key.hasPrefix("GHOSTTY_") || key.hasPrefix("CMUX_")
        || key.hasPrefix("ZMX_") || key.hasPrefix("AMX_")
        || key == "AWESOMUX_PROFILE"
    {
        unsetenv(key)
    }

    if let resourcePath = Bundle.main.resourcePath {
        let ownGhosttyResources = resourcePath + "/ghostty"
        // Pin our bundled resources only when shell integration is staged.
        // A bare directory would suppress OSC 133 and prevent libghostty's
        // fallback to selfExePath detection.
        if FileManager.default.fileExists(atPath: ownGhosttyResources + "/shell-integration") {
            setenv("GHOSTTY_RESOURCES_DIR", ownGhosttyResources, 1)
        }
    }
}

package struct AwesoMuxApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State var sessionStore: SessionStore
    @State var ghosttyRuntime: GhosttyRuntime
    @State var updateController: UpdateController
    @State var agentPlugins = AgentPluginSettingsViewModel()
    @State var workspaceEditRequest: WorkspaceEditRequest?
    @State var paneEditRequest: PaneEditRequest?
    @State var workspaceGroupCreateRequest: WorkspaceGroupCreateRequest?
    @State var remoteWorkspaceGroupCreateRequest: RemoteWorkspaceGroupCreateRequest?
    @State var sshWorkspaceConnectRequest: SSHWorkspaceConnectRequest?
    @State var workspaceGroupRenameRequest: WorkspaceGroupRenameRequest?
    @State var projectTranscriptBrowserRequest: ProjectTranscriptBrowserRequest?
    @State var projectTranscriptOpenTask: Task<Void, Never>?
    @State var projectTranscriptFocusIntent: DocumentComposeTabActionHandler.FocusIntent?
    @State var projectTranscriptRenderGate = AgentTranscriptRenderGate()
    @State var missionControlPresented = false
    @State var missionControlTarget: (session: UUID, pane: UUID)?
    @State var quickSettingsRequest: QuickSettingsRequest?
    @State var remoteMarkdownPathOpenRequest: RemoteMarkdownPathOpenRequest?
    /// Last submitted typed path per SSH destination, used to prefill the
    /// remote-markdown sheet so a retry after a failed fetch starts from the
    /// previous attempt instead of an empty field.
    @State var remoteMarkdownTypedPathHistory = RemoteMarkdownTypedPathHistory()
    @State var remoteFileContextEditor = RemoteFileContextEditor.shared
    @State var sshFeaturesPresenter =
        RemoteAdditionalSSHFeaturesSheetPresenter.shared
    // True only after a request sheet's content appeared. `onDismiss` semantics
    // for an item that never mounted are unverified, and a wedge heal that nils
    // a request must never count as a dismissal for the shared offer replay.
    @State var activeSheetDidPresent = false
    @State var sheetWedgeReconciliationWorkItem: DispatchWorkItem?
    @State var recoveryWarning: SessionPersistence.SessionRecoveryWarning?
    @State var remoteCloseRefreshesInFlight: Set<String> = []
    @State var didPresentRecoveryWarning = false
    /// Turning "Restore workspaces" on validates the snapshot mid-session; use
    /// wording that does not imply the user's current workspaces were wiped.
    /// This flag stays set for the process: the launch warning is assigned in
    /// `init`, and every warning after the first toggle is mid-session. Any new
    /// site assigning `recoveryWarning` directly must set this flag explicitly.
    @State var recoveryWarningAppearedMidSession = false
    @State var isRecoveryReplacementInProgress = false
    @State var recoveryReplacementSuccessID: UUID?
    @State var sessionSaveFailure: SessionPersistence.RecoverySnapshotReplacementError?
    @State var floatingPanelController = TerminalPanelController(mode: .floating)
    @State var popUpTerminalController = TerminalPanelController(mode: .companion)
    // Detached SwiftUI roots need the settings store on appear because they
    // cannot inherit the main window's appearance environment.
    @State var commandPaletteController = CommandPaletteController()
    @State var keyboardCheatsheetController = KeyboardCheatsheetController()
    @State var aboutPanelController = AboutPanelController()
    @State var firstRunTourController: FirstRunTourController
    @State var sessionManagerController = SessionManagerController()
    @State var sessionManagerModel: SessionManagerModel
    @State var worktreeManagerController = WorktreeManagerController()
    @State var worktreeManagerModel: WorktreeManagerModel?
    @State var diagnosticsModel: DiagnosticsModel
    /// The SwiftUI-native window action, captured from the window's environment
    /// so App-level wiring can open scenes without AppKit selectors.
    @State var openWindowAction: OpenWindowAction?
    @State var terminalAppearancePreferencesCache: TerminalAppearancePreferencesCache
    @State var appSettingsStore: AppSettingsStore
    @State var terminalBrowserSettings: TerminalBrowserSettingsModel
    @State var localAPIAccessStore: LocalAPIAccessStore
    @State var customCommandStore = CustomCommandStore()
    @State var agentSetupStore = AgentSetupStore()
    @State var settingsSectionRequest = SettingsSectionRequest()
    @State var isCloseConfirmAlertPresented = false
    @State var sidebarPresentationCommandMailbox = SidebarPresentationCommandMailbox()
    @State var sidebarWidthToggleRequestID: UUID?
    @State var isSidebarPersistentlyHidden = SidebarPresentationPreferenceStore().isHidden()
    @State var sidebarCommandTargetAvailability = SidebarCommandTargetAvailability()
    @State var quickRunToast: QuickRunToast?
    @State var isConfigurationReloadInProgress = false
    /// Carries workspace order across consecutive Previous/Next presses so a
    /// sticky release mid-walk cannot reorder the list underfoot. Any selection
    /// change from another path invalidates it.
    @State var workspaceTraversalRun: WorkspaceNavigationOrder.TraversalRun?
    @State var documentTabActions = DocumentComposeTabActionHandler()
    @State var primaryPaneTree = PrimaryPaneTree()
    @State var branchChangesCoordinator = BranchChangesCoordinator()
    @State var pullRequestDocumentGeneration: UUID?
    @State var pullRequestDocumentTask: Task<Void, Never>?
    @State var remoteMarkdownRefreshCoordinator: RemoteMarkdownRefreshCoordinator
    @State var daemonRecoveryMetadataSynchronizer = DaemonRecoveryMetadataSynchronizer()

    static let logger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "sidebar"
    )

    static let sheetWedgeLogger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "SheetWedgeRecovery"
    )

    var preferredScheme: ColorScheme? {
        appSettingsStore.appearance.value.theme.colorScheme
    }

    var keyboardConfig: KeyboardConfig {
        appSettingsStore.keyboard.value
    }

    func shortcut(_ binding: KeyBinding) -> KeyBinding {
        KeyboardShortcutCatalog.resolved(binding, keyboard: keyboardConfig)
    }

    func shortcuts(_ bindings: [KeyBinding]) -> [KeyBinding] {
        KeyboardShortcutCatalog.resolved(bindings, keyboard: keyboardConfig)
    }

    package init() {
        _ = AwesoMuxApplication.installAsSharedApplicationIfNeeded()
        DesignSystemFonts.registerBundledFonts()

        // Ghostty snapshots the process environment when it builds each PTY's
        // base env. Drop stale launcher-only terminal context once, before the
        // runtime starts, instead of mutating process env around every surface.
        sanitizeInheritedTerminalContextFromProcessEnvironment()
        let runtimeProfile = AppRuntimeProfile.current
        let supportDirectoryURL = runtimeProfile.supportDirectoryURL
        let localAPIAccessStore = LocalAPIAccessStore(
            profile: runtimeProfile.environmentValue,
            supportDirectoryURL: supportDirectoryURL
        )
        Self.removeLegacyAnalytics(in: supportDirectoryURL)
        let diagnosticEvents = LocalDiagnosticEventRecorder()
        let appSettingsStore = Self.bootstrapSettings(runtimeProfile: runtimeProfile, diagnosticEvents: diagnosticEvents)
        let terminalAppearancePreferencesCache = Self.initialPreferences(appSettingsStore)
        let remoteMarkdownRefreshCoordinator = RemoteMarkdownRefreshCoordinator()
        let loadResult = Self.restoreSessions(appSettingsStore, coordinator: remoteMarkdownRefreshCoordinator)
        _appSettingsStore = State(initialValue: appSettingsStore)
        AppDialog.settings = appSettingsStore
        RemoteMarkdownReadRouting.appSettingsStore = appSettingsStore
        _localAPIAccessStore = State(initialValue: localAPIAccessStore)
        loadResult.store.remoteCarrierCloseHandler = {
            AmxBackend.killSessionsDetached($0, context: "remote-carrier-close")
        }
        _sessionStore = State(initialValue: loadResult.store)
        _remoteMarkdownRefreshCoordinator = State(initialValue: remoteMarkdownRefreshCoordinator)
        Self.recordRestore(loadResult, events: diagnosticEvents)
        let diagnosticsModel = DiagnosticsModel(
            sessionStore: loadResult.store,
            eventRecorder: diagnosticEvents
        )
        _diagnosticsModel = State(initialValue: diagnosticsModel)
        _firstRunTourController = State(initialValue: Self.initialTour())
        let ghosttyRuntime = Self.makeRuntime(appSettingsStore, preferences: terminalAppearancePreferencesCache, events: diagnosticEvents)
        let terminalBrowserSettings = TerminalBrowserSettingsModel(settings: appSettingsStore)
        terminalBrowserSettings.attach(runtime: ghosttyRuntime, store: loadResult.store)
        Task { await terminalBrowserSettings.refresh() }
        _terminalBrowserSettings = State(initialValue: terminalBrowserSettings)
        _ghosttyRuntime = State(initialValue: ghosttyRuntime)
        _updateController = State(initialValue: UpdateController())
        _terminalAppearancePreferencesCache = State(initialValue: terminalAppearancePreferencesCache)
        _recoveryWarning = State(initialValue: loadResult.recoveryWarning)
        _sessionManagerModel = State(
            initialValue: SessionManagerModel(
                store: loadResult.store,
                settings: appSettingsStore
            ))
        appDelegate.startLocalAPI(
            store: loadResult.store,
            runtime: ghosttyRuntime,
            accessStore: localAPIAccessStore
        )
    }

    private static func bootstrapSettings(
        runtimeProfile: AppRuntimeProfile, diagnosticEvents: LocalDiagnosticEventRecorder
    ) -> AppSettingsStore {
        let mapDiagnosticTrigger: (AppSettingsDiagnosticTrigger) -> LocalDiagnosticConfigurationTrigger = {
            $0 == .manual ? .manual : .watcher
        }
        let appSettingsStore = AppSettingsStore(
            fileStore: ConfigFileStore(
                pathResolver: ConfigPathResolver(
                    homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
                    configDirectoryName: runtimeProfile.configDirectoryName
                )
            ),
            diagnosticEventHandler: { event in
                switch event {
                case let .reloadSucceeded(trigger):
                    diagnosticEvents.record(
                        .configurationReloaded(
                            trigger: mapDiagnosticTrigger(trigger)
                        ))
                case let .reloadRejected(trigger):
                    diagnosticEvents.record(
                        .configurationRejected(
                            trigger: mapDiagnosticTrigger(trigger)
                        ))
                case .resetAfterDeletion:
                    diagnosticEvents.record(.configurationReset)
                case .resetAfterDeletionRejected:
                    diagnosticEvents.record(.configurationResetRejected)
                }
            }
        )
        appSettingsStore.bootstrap()
        RemoteHelperInstaller.installPolicy = { [weak appSettingsStore] remote in
            appSettingsStore?.workspaces.value.helperInstallPolicy(for: remote.sshDestination) ?? .ask
        }
        // Seeded here for two reasons, both of which are the same bug class.
        // `loadSource` is only this launch's answer in the window between
        // `bootstrap()`, which sets it, and `startWatching()`, which turns any
        // vnode event in the config directory into a reload that rewrites it to
        // `.existingFile`. And a launch that creates the config but dies before
        // the scene mounts must still have classified itself, or launch two
        // reads `.existingFile` and permanently suppresses onboarding for a
        // genuinely new user. The write is idempotent (see the policy), so
        // running it on every launch costs nothing.
        FirstRunTourPolicy.seedSeenFlagIfNeeded(loadSource: appSettingsStore.loadSource)
        appSettingsStore.startWatching()
        return appSettingsStore
    }
}
