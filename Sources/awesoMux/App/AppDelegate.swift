import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPIAccess
import DesignSystem
import os
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let logger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "lifecycle"
    )
    var localAPIService: LocalAPIService?
    var sessionStore: SessionStore?
    var appSettingsStore: AppSettingsStore?
    var ghosttyRuntime: GhosttyRuntime?
    var floatingPanelController: TerminalPanelController?
    var popUpTerminalController: TerminalPanelController?
    /// Opens SwiftUI `Window` scenes. Injected via `bind(_:)` because opening a
    /// scene needs an `OpenWindowAction` captured from a view's environment —
    /// the delegate has no environment of its own.
    var openSettings: (() -> Void)?
    var openPrimaryWindow: (() -> Void)?
    private var openTerminalFile: ((TerminalFileOpenRequest) -> Void)?
    private var pendingOpenFileURLs: [URL] = []
    let notificationBridge = WorkspaceNotificationBridge()
    lazy var menuBarMiniStatusItemController = MenuBarMiniStatusItemController(
        menuProvider: { [weak self] in
            self?.makeDockCommandMenu()
        }
    )
    /// Deep link from a notification click that arrived before `bind(...)`
    /// gave us a session store (cold launch via notification). Replayed and
    /// cleared in `bind`.
    var pendingDeepLinkSessionID: TerminalSession.ID?
    var notificationTracker = WorkspaceNotificationTracker()
    var pendingPermissionNotificationTask: Task<Void, Never>?
    var permissionNotificationClock: any Clock<Duration> = ContinuousClock()
    var dockBounceTracker = WorkspaceDockBounceTracker()
    var workspaceAnnouncementTracker = WorkspaceAttentionAnnouncementTracker()
    var pendingWorkspaceAnnouncements: [WorkspaceAttentionAnnouncementTracker.Announcement] = []
    var pendingWorkspaceAnnouncementTask: Task<Void, Never>?
    var remoteConnectivityObserver: RemoteConnectivityObserver?
    var lastDockBadgeTotal = 0
    var pendingDockBadgeAnnouncement: Task<Void, Never>?
    var focusObservers: [NSObjectProtocol] = []
    private var didBindOnce = false
    var isQuitRiskAlertPresented = false
    var quitWasCancelledWithNoWindowsOpen = false
    var lastTerminateTrigger: String = "nil"
    let validatedPrimaryWindows = NSHashTable<NSWindow>.weakObjects()
    var didInstallPrimaryWindowFrameSaver = false
    /// Coalesce window-frame saves over a live-resize/move stream — only persist
    /// the settled frame once the stream goes quiet.
    static let frameSaveDebounceInterval: TimeInterval = 0.2
    static let systemQuitWarningTimeout: TimeInterval = 4.0
    var pendingPrimaryWindowFrameSave: DispatchWorkItem?
    var pendingSystemQuitWarningTimeout: DispatchWorkItem?
    weak var primaryWindowForFrameSave: NSWindow?
    var isSystemQuitWarningPresented = false
    /// AppKit termination is deferred while bridge mutations are cancelled and
    /// exact cleanup drains. Production bridge exec bounds cap this at roughly
    /// 30 seconds (15 seconds for an active mutation, then 15 for concurrent
    /// cleanup); the app remains open rather than exiting ahead of cleanup.
    var isBridgeTerminationDrainInProgress = false
    let windowOrderDiagnostics = WindowOrderDiagnostics()

    /// True when `applicationShouldTerminate` is firing as part of a system
    /// logout / restart / shutdown sequence (rather than a user-initiated
    /// Cmd-Q / menu Quit / Dock Quit). We detect this via the AppleEvent that
    /// triggered termination — `kAEQuitReason` is set to one of the system
    /// reason codes. `NSApp.currentEvent` cannot tell these apart.
    var isSystemInitiatedQuit: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
            let reasonDescriptor = event.attributeDescriptor(forKeyword: kAEQuitReason)
        else {
            return false
        }
        switch reasonDescriptor.enumCodeValue {
        case kAELogOut, kAEReallyLogOut, kAEShowRestartDialog,
            kAEShowShutdownDialog, kAERestart, kAEShutDown:
            return true
        default:
            return false
        }
    }

    /// Dock-click reactivation. When the user clicks the awesoMux Dock
    /// icon while the app is running but has no visible windows (typical
    /// after they closed the only window without quitting), macOS calls
    /// this. The stable primary scene id lets the delegate reopen the
    /// singleton primary `Window` through the same captured action used by
    /// Dock-menu workspace commands.
    ///
    /// We intentionally do NOT pop the recently-closed buffer here.
    /// Clicking the Dock icon means "give me my app back," not "restore
    /// the workspace I last closed." Auto-popping would surprise the user
    /// every time they click Dock after closing a window — the buffer is
    /// reachable from inside the new window via ⌘+⇧+T, which is the right
    /// place for an explicit reopen gesture. Matches Safari's Dock-icon
    /// behavior (Safari does NOT auto-reopen the last closed tab on Dock
    /// click; Cmd+Shift+T inside the window does).
    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows: Bool
    ) -> Bool {
        WindowOrderDiagnostics.logApplicationReopen(hasVisibleWindows: hasVisibleWindows)
        guard !hasVisibleWindows else { return true }
        // hasVisibleWindows is also false when the only primary window is
        // miniaturized; surfacePrimaryWindow prefers that window (and
        // deminiaturizes it) before falling back to opening the scene.
        surfacePrimaryWindow()
        return false
    }

}

extension AppDelegate {
    /// Bind the session store and Ghostty runtime, then install focus
    /// observers. Idempotent across repeat invocations from SwiftUI's
    /// `.onAppear` (not guaranteed one-shot for `Window` content):
    /// only the first bind seeds the tracker baselines; later calls just
    /// refresh the references and re-evaluate against current focus.
    ///
    /// These references are expected to be `@State`-stable for the app's
    /// lifetime — the re-assignment on every `.onAppear` is a no-op in
    /// practice. If a future refactor makes them non-stable, the focus
    /// tracker baselines (seeded once via `didBindOnce`) will diverge from
    /// the new instance.
    func startLocalAPI(
        store: SessionStore,
        runtime: GhosttyRuntime,
        accessStore: LocalAPIAccessStore
    ) {
        guard localAPIService == nil else { return }
        localAPIService = LocalAPIService.start(
            store: store, runtime: runtime, accessStore: accessStore,
            raiseWindow: { [weak self] in self?.surfacePrimaryWindow() },
            evictFloatingSlot: { [weak self] in self?.floatingPanelController?.evictFloatingSlot(for: $0) }
        )
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let sessionStore, let openTerminalFile else {
            pendingOpenFileURLs.append(contentsOf: urls)
            return
        }
        for url in urls {
            guard url.isFileURL else { continue }
            if ["md", "markdown"].contains(url.pathExtension.lowercased()) {
                if sessionStore.selectedSession == nil {
                    sessionStore.insertSession(
                        TerminalSession(title: url.lastPathComponent, workingDirectory: url.deletingLastPathComponent().path),
                        groupName: appSettingsStore?.workspaces.value.defaultGroup ?? "awesoMux"
                    )
                }
                sessionStore.openDocumentPane(fileURL: url)
                surfacePrimaryWindow()
                continue
            }
            do {
                let request = try TerminalFileOpenRequest(url: url)
                let alert = NSAlert()
                alert.messageText = String(localized: "Run this file in awesoMux?")
                alert.informativeText = request.fileURL.path
                // Cancel comes first; opening a file never runs it on Return.
                alert.addButton(withTitle: String(localized: "Cancel"))
                alert.addButton(withTitle: String(localized: "Run"))
                guard alert.runModal() == .alertSecondButtonReturn else { continue }
                openTerminalFile(request)
            } catch {
                AppDialog.notice(
                    String(localized: "Could not open terminal file"),
                    String(
                        localized:
                            "Choose a regular executable file or an executable .command script with no control characters in its path."))
            }
        }
    }

    struct WindowActions {
        let openSettings: () -> Void
        let openPrimaryWindow: () -> Void
        let openTerminalFile: (TerminalFileOpenRequest) -> Void
    }

    struct PanelControllers {
        let floating: TerminalPanelController
        let companion: TerminalPanelController
    }

    func bind(
        sessionStore: SessionStore,
        ghosttyRuntime: GhosttyRuntime,
        panels: PanelControllers,
        appSettingsStore: AppSettingsStore,
        actions: WindowActions
    ) {
        self.sessionStore = sessionStore
        self.ghosttyRuntime = ghosttyRuntime
        self.floatingPanelController = panels.floating
        self.popUpTerminalController = panels.companion
        self.appSettingsStore = appSettingsStore
        self.openSettings = actions.openSettings
        self.openPrimaryWindow = actions.openPrimaryWindow
        self.openTerminalFile = actions.openTerminalFile
        configureRuntime(ghosttyRuntime, sessionStore: sessionStore, appSettingsStore: appSettingsStore)
        if !didBindOnce {
            ghosttyRuntime.applyTerminalSettings()
            notificationTracker.reset(groups: sessionStore.groups)
            dockBounceTracker.reset(groups: sessionStore.groups)
            workspaceAnnouncementTracker.reset(groups: sessionStore.groups)
            remoteConnectivityObserver = RemoteConnectivityObserver(
                networkPathChanged: {
                    Task {
                        await ForgeBudget.shared.connectivityRestored()
                        PullRequestFeed.connectivityRestored()
                    }
                },
                invalidateRemoteConnectivityEvidence: {
                    sessionStore.invalidateRemoteConnectivityEvidence()
                })
            remoteConnectivityObserver?.start()
            installFocusObservers()
            didBindOnce = true
        }
        // Flush anything an observer dropped during the pre-bind window
        // (the gap between applicationDidFinishLaunching and the first
        // .onAppear), AND give a re-bind a chance to surface a newly-arrived
        // attention episode against the latest focus state.
        evaluateAndPostNotifications()

        // Cold-launch deep link: a notification click can deliver didReceive
        // before the store is bound (delegate registers in
        // applicationDidFinishLaunching; bind runs on root-view .onAppear),
        // which would otherwise silently drop the click. Same pre-bind
        // defense as evaluateAndPostNotifications above.
        if let pendingDeepLinkSessionID {
            self.pendingDeepLinkSessionID = nil
            selectDeepLinkedSession(pendingDeepLinkSessionID, in: sessionStore)
        }
        if !pendingOpenFileURLs.isEmpty {
            let urls = pendingOpenFileURLs
            pendingOpenFileURLs.removeAll()
            DispatchQueue.main.async { [weak self] in
                self?.application(NSApp, open: urls)
            }
        }
    }

    private func configureRuntime(
        _ ghosttyRuntime: GhosttyRuntime, sessionStore: SessionStore, appSettingsStore: AppSettingsStore
    ) {
        ghosttyRuntime.configureOutputMarksAttentionProvider {
            appSettingsStore.workspaces.value.outputMarksNeedsAttention
        }
        ghosttyRuntime.configureClipboardWritePolicyProvider {
            appSettingsStore.terminal.value.clipboardWritePolicy
        }
        ghosttyRuntime.configureConfirmClipboardReadProvider {
            appSettingsStore.terminal.value.confirmClipboardRead
        }
        ghosttyRuntime.configureCopyOnSelectProvider {
            appSettingsStore.terminal.value.copyOnSelect
        }
        ghosttyRuntime.configureCommandBridgeEnabledProvider {
            appSettingsStore.terminal.value.commandBridgeEnabled
        }
        ghosttyRuntime.remoteBrowserSettingsStore = appSettingsStore
        ghosttyRuntime.configureAgentIntegrationsProvider {
            appSettingsStore.agentIntegrations.value
        }
        ghosttyRuntime.configureOpenDocumentHandler { [weak sessionStore] url in
            // Weak capture: the handler must not keep the store alive past its
            // natural lifetime. If the store is gone, silently drop the open.
            sessionStore?.openDocumentPane(fileURL: url)
        }
        // Live read (not a stored flag): the popover is .transient and closes on
        // any outside click without notifying our code, so only isShown at open
        // time is trustworthy.
        DocumentComposeGuard.isComposing = {
            DocumentPaneView.activeCommentPopover?.isShown == true
        }
        notificationBridge.configurePreferencesProvider {
            NotificationPreferences(config: appSettingsStore.notifications.value)
        }
    }

    /// Single funnel for notification deep links (immediate `didReceive` and
    /// the cold-launch replay in `bind`). The workspace can be closed between
    /// notification post and click — assigning a dangling ID would strand the
    /// app on "no workspace" with commands gated off, so drop it instead.
    func selectDeepLinkedSession(
        _ sessionID: TerminalSession.ID,
        in sessionStore: SessionStore
    ) {
        guard sessionStore.session(id: sessionID) != nil else {
            logger.info("dropping notification deep link to closed workspace \(sessionID, privacy: .public)")
            return
        }
        sessionStore.selectedSessionID = sessionID
        surfacePrimaryWindow()
    }
}
