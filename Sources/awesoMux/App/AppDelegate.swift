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
    private var pendingDeepLinkSessionID: TerminalSession.ID?
    private(set) var notificationTracker = WorkspaceNotificationTracker()
    private(set) var pendingPermissionNotificationTask: Task<Void, Never>?
    var permissionNotificationClock: any Clock<Duration> = ContinuousClock()
    private var dockBounceTracker = WorkspaceDockBounceTracker()
    private var workspaceAnnouncementTracker = WorkspaceAttentionAnnouncementTracker()
    private var pendingWorkspaceAnnouncements: [WorkspaceAttentionAnnouncementTracker.Announcement] = []
    private var pendingWorkspaceAnnouncementTask: Task<Void, Never>?
    var remoteConnectivityObserver: RemoteConnectivityObserver?
    private var lastDockBadgeTotal = 0
    private var pendingDockBadgeAnnouncement: Task<Void, Never>?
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
    private func selectDeepLinkedSession(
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

extension AppDelegate {
    func requestNotificationAuthorizationIfNeeded(_ inputs: NotificationPrimePolicy.Inputs) {
        guard NotificationPrimePolicy.shouldPrime(inputs) else { return }
        notificationBridge.requestAuthorizationWithExplanationIfNeeded()
    }

    var isNotificationRequestInFlight: Bool {
        notificationBridge.isAuthorizationRequestInFlight
    }

    /// Re-evaluate the attention policy against the current store + focus
    /// state and post any newly-eligible interruptive notifications.
    /// Invoked on session-group changes, app-focus changes, and bind.
    ///
    /// `isAppActiveOverride` lets focus-edge observers pin the focus state
    /// at observation time. Without it, a `Task { @MainActor }` hop reads
    /// `NSApp.isActive` at task-execution time — and a quick resign/become
    /// flap inside the hop would have us evaluating a `didResignActive`
    /// event as if the app were still active, suppressing the deferred
    /// banner.
    func evaluateAndPostNotifications(isAppActiveOverride: Bool? = nil) {
        guard let sessionStore else {
            return
        }

        let isAppActive = isAppActiveOverride ?? NSApp.isActive
        let outputMarksNeedsAttention =
            appSettingsStore?
            .config
            .workspaces
            .outputMarksNeedsAttention ?? true
        let notificationConfig = appSettingsStore?.notifications.value ?? .defaultValue
        let notificationPreferences = NotificationPreferences(config: notificationConfig)
        let events = notificationTracker.notificationEvents(
            afterUpdating: sessionStore.groups,
            selectedSessionID: sessionStore.selectedSessionID,
            isAppActive: isAppActive,
            outputMarksNeedsAttention: outputMarksNeedsAttention,
            notifyOnNeedsAttention: notificationConfig.notifyOnNeedsAttention,
            notifyOnTurnDone: notificationConfig.notifyOnTurnDone,
            turnDoneAlertsWhenFocused: notificationConfig.turnDoneAlertsWhenFocused
        )
        schedulePermissionNotification()
        let shouldBounceDock = dockBounceTracker.shouldRequestDockBounce(
            afterUpdating: sessionStore.groups,
            isAppActive: isAppActive,
            outputMarksNeedsAttention: outputMarksNeedsAttention,
            allowsDockBounce: notificationPreferences.shouldBounceDockForNeedsAttention()
        )

        for event in events {
            notificationBridge.postWorkspaceNotification(event)
        }
        if shouldBounceDock {
            requestDockAttentionBounce()
        }

        // WCAG 4.1.3: speak the rollup transition a VoiceOver user can't see on
        // the sidebar badge. Tracked separately from the banner because it also
        // covers `.done`/`.error` (which don't bump unread) and stays specific to
        // the workspace + loudest agent. Debounced so a burst doesn't machine-gun.
        let announcements = workspaceAnnouncementTracker.announcements(
            afterUpdating: sessionStore.groups,
            selectedSessionID: sessionStore.selectedSessionID,
            isAppActive: isAppActive
        )
        scheduleWorkspaceAttentionAnnouncement(announcements)
    }

    private func schedulePermissionNotification() {
        pendingPermissionNotificationTask?.cancel()
        pendingPermissionNotificationTask = nil
        if let deadline = notificationTracker.nextNotificationDeadline {
            let clock = permissionNotificationClock
            pendingPermissionNotificationTask = Task { @MainActor [weak self] in
                do {
                    try await clock.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                self.pendingPermissionNotificationTask = nil
                self.evaluateAndPostNotifications()
            }
        }
    }

    private func scheduleWorkspaceAttentionAnnouncement(
        _ announcements: [WorkspaceAttentionAnnouncementTracker.Announcement]
    ) {
        guard !announcements.isEmpty else {
            return
        }
        pendingWorkspaceAnnouncements.append(contentsOf: announcements)
        // Non-resetting batch drain: a single drain task
        // owns one fair 500ms window. Later announcements ride the in-flight
        // window instead of cancelling-and-restarting it — a resetting timer let
        // a steady trickle of crossings starve an earlier valid announcement
        // past its own window, where the live recheck then dropped it.
        guard pendingWorkspaceAnnouncementTask == nil else {
            return
        }
        pendingWorkspaceAnnouncementTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self else {
                return
            }
            self.pendingWorkspaceAnnouncementTask = nil
            let batch = self.pendingWorkspaceAnnouncements
            self.pendingWorkspaceAnnouncements = []
            self.drainWorkspaceAttentionAnnouncements(batch)
        }
    }

    /// Rebuild queued announcements from the live rollup at delivery.
    /// VoiceOver needs the current title and winning agent even when the
    /// state hasn't changed. Skip workspaces that no longer need attention.
    private func drainWorkspaceAttentionAnnouncements(
        _ batch: [WorkspaceAttentionAnnouncementTracker.Announcement]
    ) {
        let live = WorkspaceAttentionAnnouncementTracker.reconcile(batch) { [weak self] sessionID in
            guard let session = self?.sessionStore?.session(id: sessionID) else {
                return nil
            }
            let rollup = session.agentRollup()
            guard WorkspaceAttentionAnnouncementTracker.isAnnounceWorthy(rollup.state),
                !WorkspaceAttentionAnnouncementTracker.isDuplicateOfSpecificAnnouncement(rollup)
            else {
                return nil
            }
            return WorkspaceAttentionAnnouncementTracker.Announcement(
                sessionID: sessionID,
                title: session.title,
                agentKind: rollup.winningAgentKind,
                state: rollup.state
            )
        }
        WorkspaceAttentionAnnouncementDelivery.deliver(live)
    }

    // Focus changes need to re-fire the policy evaluation.
    // Otherwise an attention transition that landed while the user was
    // looking at awesoMux (visible-state-only) never gets the interruptive
    // banner upgrade when they later look away.
    //
    // `NSApp.isActive` does not change on a Spaces switch alone. Observing
    // active-space changes would interrupt macOS's VoiceOver Space-name
    // announcement without changing the policy result. The
    // `didResign/didBecomeActive` pair covers effective foreground changes.
    private func installFocusObservers() {
        let appCenter = NotificationCenter.default

        let resigned = appCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.evaluateAndPostNotifications(isAppActiveOverride: false)
                // Quiet-moment surface GC: the user just task-switched away.
                // Sweep any libghostty surfaces orphaned by a previous
                // session/pane removal that didn't route through
                // `discardSurfaces(for:)`. Non-destructive — only touches
                // surfaces whose pane IDs aren't referenced by any main or
                // floating session.
                self?.reconcileGhosttySurfaces()
            }
        }

        let became = appCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.evaluateAndPostNotifications(isAppActiveOverride: true)
            }
        }

        focusObservers = [resigned, became]
    }

    /// Sweep libghostty surfaces that aren't referenced by any main or
    /// floating session. Belt-and-suspenders against pane-removal paths
    /// that don't route through `runtime.discardSurfaces(for:)` — runs at
    /// quiet moments (app resign-active) so the work doesn't fight a hot
    /// interaction. Safe to call any time: the retain set unions main and
    /// floating stores, so live surfaces are always covered.
    private func reconcileGhosttySurfaces() {
        guard let ghosttyRuntime, let sessionStore else {
            return
        }
        let retainedPaneIDs = SurfaceRetainSet.paneIDs(
            mainGroups: sessionStore.groups,
            auxiliaryPaneIDs: (floatingPanelController?.retainedPaneIDs ?? [])
                .union(popUpTerminalController?.retainedPaneIDs ?? [])
        )
        ghosttyRuntime.discardSurfacesNotIn(retainedPaneIDs)
    }

    private func requestDockAttentionBounce() {
        guard !NSApp.isActive else {
            return
        }
        _ = NSApp.requestUserAttention(.informationalRequest)
    }

    func updateDockBadge(total: Int) {
        NSApp.dockTile.badgeLabel = total > 0 ? "\(total)" : nil

        if total == 0 {
            pendingDockBadgeAnnouncement?.cancel()
            pendingDockBadgeAnnouncement = nil
        } else if total > lastDockBadgeTotal {
            scheduleDockBadgeAnnouncement()
        }

        lastDockBadgeTotal = total
    }

    // Frontmost-app mirror of the dock badge transition for VoiceOver users.
    // Cross-app delivery is handled by `WorkspaceNotificationBridge` via
    // `UNUserNotificationCenter` (`.timeSensitive`); a posted accessibility
    // announcement on a backgrounded `NSApplication.shared` is not reliably
    // spoken. The `@MainActor` isolation makes the cancel-then-reassign atomic.
    private func scheduleDockBadgeAnnouncement() {
        pendingDockBadgeAnnouncement?.cancel()
        pendingDockBadgeAnnouncement = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else {
                return
            }

            let total = lastDockBadgeTotal
            guard total > 0 else {
                return
            }

            NSAccessibility.post(
                element: NSApplication.shared,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: dockBadgeAnnouncement(total: total),
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ]
            )
        }
    }

    private func dockBadgeAnnouncement(total: Int) -> String {
        LocalizedPluralStrings.dockBadgeSessionsNeedAttention(total: total)
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    // nonisolated — do not access AppDelegate's @MainActor state directly
    // from this method without checking. UNUserNotificationCenterDelegate
    // methods are documented to be delivered on the main thread, so
    // `MainActor.assumeIsolated` is the right idiom: cheap, synchronous,
    // crashes loudly if Apple's contract ever changes.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Foreground awesoMux already shows the visibleState channels
        // (sidebar dot, tab indicator, dock badge + AX announcement).
        // Adding a banner + sound on top is overkill in foreground and
        // also makes a VoiceOver user hear the banner read AND the dock
        // badge announcement back-to-back. Reserve the banner for the
        // away case; let the foreground path stay quiet save for the
        // already-firing visibleState channels.
        let isActive = MainActor.assumeIsolated { NSApp.isActive }
        let isTurnDone =
            notification.request.content.userInfo[
                WorkspaceNotificationUserInfoKey.kind
            ] as? String == WorkspaceNotificationUserInfoKey.turnDoneKindValue
        let options = MainActor.assumeIsolated {
            notificationBridge.foregroundPresentationOptions(
                isAppActive: isActive,
                isTurnDone: isTurnDone
            )
        }
        completionHandler(options)
    }

    /// Clicking (or acting on) a workspace-needs-attention banner brings the
    /// app forward and selects the workspace it was posted for. Group
    /// expansion, if the workspace's group is collapsed, is handled by
    /// `SidebarView`'s own `onChange(of: selectedSessionID)` — that also
    /// covers every other way selection can land in a collapsed group
    /// (⌘+number, prev/next workspace), so it isn't duplicated here.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        MainActor.assumeIsolated {
            guard let sessionID = WorkspaceNotificationRouting.sessionID(fromUserInfo: userInfo) else {
                return
            }
            NSApp.activate(ignoringOtherApps: true)
            if let sessionStore {
                selectDeepLinkedSession(sessionID, in: sessionStore)
            } else {
                // Cold launch: store not bound yet — bind(...) replays this.
                pendingDeepLinkSessionID = sessionID
            }
        }
        completionHandler()
    }
}

extension SessionStore {
    var hasWorkspaceNeedingInputForMenuBar: Bool {
        Self.hasWorkspaceNeedingInputForMenuBar(
            groups: groups,
            unansweredTurnPaneIDs: unansweredTurnPaneIDs
        )
    }

    static func hasWorkspaceNeedingInputForMenuBar(
        groups: [SessionGroup],
        unansweredTurnPaneIDs: Set<TerminalPane.ID>
    ) -> Bool {
        groups.contains { group in
            group.sessions.contains {
                $0.needsAcknowledgement
                    || $0.hasUnansweredTurn(in: unansweredTurnPaneIDs)
            }
        }
    }
}
