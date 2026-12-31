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

extension AwesoMuxApp {
    @SceneBuilder
    package var body: some Scene {
        let remoteAdditionalSSHFeaturesRequest = sshFeaturesPresenter.request
        let sshFeaturesBinding = Binding(
            get: { remoteAdditionalSSHFeaturesRequest },
            set: { sshFeaturesPresenter.request = $0 }
        )

        Window("awesoMux", id: AwesoMuxSceneID.primary) {
            let rootContent = primaryWindowContent(sshFeaturesBinding: sshFeaturesBinding)
            let rootContentAfterAppear =
                rootContent
                .onAppear {
                    sessionStore.beforeCompanionReturns = { [documentTabActions] sessionID, tabID in
                        documentTabActions.captureScroll(in: sessionID, tabID: tabID)
                    }
                    commandPaletteController.appSettingsStore = appSettingsStore
                    keyboardCheatsheetController.appSettingsStore = appSettingsStore
                    aboutPanelController.appSettingsStore = appSettingsStore
                    firstRunTourController.appSettingsStore = appSettingsStore
                    firstRunTourController.browserSettings = terminalBrowserSettings
                    firstRunTourController.onCreateFirstWorkspace = { paletteActions.newWorkspace() }
                    appDelegate.notificationBridge.defersAutomaticAuthorization = { [firstRunTourController] in
                        firstRunTourController.isVisible
                    }
                    firstRunTourController.requestNotificationAuthorization = { completion in
                        appDelegate.notificationBridge.requestAuthorizationFromUser(completion: completion)
                    }
                    sessionManagerController.appSettingsStore = appSettingsStore
                    sessionManagerController.onConfigureAutoCleanup = {
                        openSettingsWindow(section: .terminal)
                    }
                    worktreeManagerController.appSettingsStore = appSettingsStore
                    appDelegate.bind(
                        sessionStore: sessionStore,
                        ghosttyRuntime: ghosttyRuntime,
                        panels: .init(floating: floatingPanelController, companion: popUpTerminalController),
                        appSettingsStore: appSettingsStore,
                        actions: .init(
                            openSettings: { openSettingsWindow() },
                            openPrimaryWindow: { openPrimaryWindow() },
                            openTerminalFile: { request in runTerminalFile(request) })
                    )
                    installDisplayOnlyTitleSaveHandler()
                    appDelegate.updateDockBadge(total: sessionStore.unreadNotificationTotal)
                    appDelegate.syncMenuBarMiniStatusItem()
                    Task {
                        await daemonRecoveryMetadataSynchronizer.synchronize(
                            groups: sessionStore.groups)
                    }
                    // Inert by policy, and deliberately still here: every prime
                    // call routes through `NotificationPrimePolicy` so that one
                    // place decides, and `shouldPrime` refuses every launch
                    // evaluation. Deleting the call would leave that rule with no
                    // caller to apply it to.
                    appDelegate.requestNotificationAuthorizationIfNeeded(
                        notificationPrimeInputs(isLaunchEvaluation: true))
                    DaemonGarbageCollector.sweepIfEnabled(
                        store: sessionStore,
                        terminalSettings: appSettingsStore.terminal.value,
                        isRestoreEnabled: appSettingsStore.general.value.restoreWorkspaces,
                        hasUnresolvedRecoveryWarning: recoveryWarning != nil
                    )
                    if recoveryWarning?.preventsInitialSave != true {
                        saveSessionIfRestoreEnabled()
                    }
                    presentRecoveryWarningIfNeeded()

                    // Evaluated once, from this launch's snapshot. Closing the last
                    // group later returns the tree to `.firstLaunch`; that must not
                    // resurrect the tour.
                    if FirstRunTourPolicy.shouldAutoPresent(
                        seenFlag: FirstRunTourPolicy.seenFlag(),
                        mode: EmptyWorkspaceMode.resolve(
                            hasRecoveryWarning: recoveryWarning != nil,
                            hasAnyGroup: !sessionStore.groups.isEmpty))
                    {
                        firstRunTourController.show(initialOnboarding: true)
                    }
                }

            let rootContentAfterSaveStatus =
                rootContentAfterAppear
                .onChange(of: sessionSaveFailure) { _, failure in
                    guard failure == .warningNotActive,
                        let warning = SessionPersistence.activeRecoveryWarning,
                        recoveryWarning?.id != warning.id
                    else { return }
                    recoveryWarning = warning
                    recoveryWarningAppearedMidSession = true
                    didPresentRecoveryWarning = false
                }

            let rootContentAfterGroupsWatch =
                rootContentAfterSaveStatus
                .onChange(of: sessionStore.groups) { _, _ in
                    saveSessionIfRestoreEnabled()
                    Task { await daemonRecoveryMetadataSynchronizer.synchronize(groups: sessionStore.groups) }
                    floatingPanelController.evictFloatingSlotsForClosedWorkspaces(in: sessionStore)
                    dismissWorkspaceEditorIfTargetClosed()
                    dismissWorkspaceGroupEditorIfTargetClosed()
                    dismissPaneEditorIfTargetClosed()
                    appDelegate.evaluateAndPostNotifications()
                    appDelegate.requestNotificationAuthorizationIfNeeded(
                        notificationPrimeInputs(isLaunchEvaluation: false))
                    appDelegate.syncMenuBarMiniStatusItem()
                }
                .onChange(of: appSettingsStore.notifications.value) { (_: NotificationConfig, _: NotificationConfig) in
                    appDelegate.requestNotificationAuthorizationIfNeeded(
                        notificationPrimeInputs(isLaunchEvaluation: false))
                }
                // Two things wait for the wizard to close. The notification
                // prime defers while it is up, and nothing else re-evaluates
                // it. The empty state's one-shot VoiceOver focus request is
                // suppressed too, and its retry observers watch the MAIN
                // window, so restore it explicitly.
                .onChange(of: firstRunTourController.isVisible) { _, isVisible in
                    guard !isVisible else { return }
                    appDelegate.requestNotificationAuthorizationIfNeeded(
                        notificationPrimeInputs(isLaunchEvaluation: false))
                    NotificationCenter.default.post(
                        name: .awEmptyWorkspaceInitialFocusShouldRestore, object: NSApp)
                }
                .task(id: worktreeRepositorySelectionID) {
                    await refreshWorktreeRepositoryContext()
                }
                // The refresh above intentionally no-ops while the manager is
                // visible (so it can't swap the hosted model out from under an
                // open panel). Once it closes, catch up: the selection may have
                // changed to a different repository while it was skipped, and
                // nothing else re-triggers the `.task(id:)` above for the SAME
                // selection ID the panel opened with.
                .onChange(of: worktreeManagerController.isVisible) { _, isVisible in
                    guard !isVisible else { return }
                    Task { await refreshWorktreeRepositoryContext() }
                }
                .onChange(of: recoveryWarning != nil, initial: true) { _, hasWarning in
                    sessionManagerModel.hasRecoveryWarning = hasWarning
                }
                // Pins live outside the group array, so the groups onChange above
                // never fires for a pin/unpin — persist them on their own signal.
                .onChange(of: sessionStore.pinnedSessionIDs) { _, _ in
                    saveSessionIfRestoreEnabled()
                }
                .onChange(of: sessionStore.selectedSessionID) { _, _ in
                    saveSessionIfRestoreEnabled()
                    // Per-workspace floating panel: show the new workspace's
                    // panel if it's open, hide otherwise (without tearing the
                    // previous workspace's slot down).
                    floatingPanelController.activeWorkspaceDidChange(
                        relativeTo: NSApp.mainWindow ?? NSApp.keyWindow,
                        sessionStore: sessionStore,
                        ghosttyRuntime: ghosttyRuntime,
                        appSettingsStore: appSettingsStore
                    )
                }
                .onChange(of: sessionStore.unreadNotificationTotal) { _, total in
                    appDelegate.updateDockBadge(total: total)
                }
                .onChange(of: sessionStore.unansweredTurnPaneIDs) { _, _ in
                    appDelegate.syncMenuBarMiniStatusItem()
                }
                // Both general-config reactions share one modifier: this chain is
                // already at the type-checker's limit and one more tips it over.
                .onChange(of: appSettingsStore.general.value) { previous, current in
                    if previous.menuBarVisibility != current.menuBarVisibility {
                        appDelegate.syncMenuBarMiniStatusItem()
                    }
                    if previous.restoreWorkspaces != current.restoreWorkspaces {
                        restoreWorkspacesSettingDidChange(isEnabled: current.restoreWorkspaces)
                    }
                }
                .onChange(of: appSettingsStore.workspaces.value.outputMarksNeedsAttention) { _, _ in
                    appDelegate.evaluateAndPostNotifications()
                }

            rootContentAfterGroupsWatch
                .onChange(of: sessionStore.selectedSessionID) { _, _ in
                    documentTabActions.clearFileBrowserRequest()
                }
                .onChange(of: appSettingsStore.keyboard.value, initial: true) { _, keyboard in
                    CurrentKeyboardShortcuts.keyboard = keyboard
                }
                .onChange(of: appSettingsStore.terminal.value.clipboardWritePolicy) { _, _ in
                    ghosttyRuntime.applyTerminalSettings()
                }
                .onChange(of: appSettingsStore.terminal.value.confirmClipboardRead) { _, _ in
                    ghosttyRuntime.applyTerminalSettings()
                }
                .onChange(of: appSettingsStore.terminal.value.copyOnSelect) { _, _ in
                    ghosttyRuntime.applyTerminalSettings()
                }
                .onChange(of: appSettingsStore.appearance.value.accent, initial: true) { _, newAccent in
                    AwAccentRuntime.current = AwAccent(configAccent: newAccent)
                    appDelegate.menuBarAccentDidChange()
                }
                .terminalAppearanceSync(
                    appSettingsStore: appSettingsStore,
                    ghosttyRuntime: ghosttyRuntime,
                    preferencesCache: terminalAppearancePreferencesCache
                )
                .onReceive(
                    NotificationCenter.default.publisher(
                        for: NSApplication.didBecomeActiveNotification
                    )
                ) { _ in
                    scheduleSheetWedgeReconciliation()
                }
                .onReceive(
                    NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
                ) { _ in
                    scheduleSheetWedgeReconciliation()
                }
                .onReceive(
                    NSWorkspace.shared.notificationCenter.publisher(
                        for: NSWorkspace.didWakeNotification
                    )
                    // Workspace notifications deliver on the posting thread;
                    // the reconciler reads AppKit and SwiftUI state.
                    .receive(on: DispatchQueue.main)
                ) { _ in
                    scheduleSheetWedgeReconciliation()
                }
                // Arm on intent transitions too: a wedge that forms with no
                // later activation signal (e.g. a view-state task setting a
                // request) would otherwise wait for a keypress on a gated
                // command. A legitimate mount attaches its sheet well inside
                // the beat and vetoes itself at recheck.
                .onChange(of: isAnySheetPresented) { wasPresented, isPresented in
                    if !wasPresented, isPresented {
                        scheduleSheetWedgeReconciliation(trigger: "intentTransition")
                    }
                }
                .onReceive(
                    NotificationCenter.default.publisher(
                        for: .awesoMuxManagedSSHOfferReplayRequested
                    )
                ) { _ in
                    replayQueuedManagedSSHOffer()
                }
                .onReceive(NotificationCenter.default.publisher(for: .openLivePullRequest)) { notification in
                    guard let pinned = notification.object as? PullRequestBadgeOpenRequest else { return }
                    openPullRequestForActivePane(pinned: pinned)
                }
                .onReceive(NotificationCenter.default.publisher(for: .openSourceControlSettings)) { notification in
                    openSettingsWindow(section: .sourceControl, host: notification.object as? String)
                }
                .onReceive(NotificationCenter.default.publisher(for: .awesoMuxFocusSidebarRequested)) { _ in
                    requestSidebarFocus()
                }
                .onReceive(NotificationCenter.default.publisher(for: .awesoMuxToggleSidebarWidthRequested)) { _ in
                    requestSidebarWidthToggle()
                }
                .onReceive(NotificationCenter.default.publisher(for: .awesoMuxToggleSidebarVisibilityRequested)) { _ in
                    requestSidebarVisibilityToggle()
                }
                .onReceive(NotificationCenter.default.publisher(for: .awesoMuxKeyboardCheatsheetRequested)) { _ in
                    toggleKeyboardCheatsheet()
                }
                .overlay(alignment: .topTrailing) {
                    VStack(alignment: .trailing, spacing: 8) {
                        if let quickRunToast {
                            QuickRunToastView(toast: quickRunToast)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                        if documentTabActions.noticeID != nil {
                            Text(DocumentComposeGuard.tabActionBlockedMessage)
                                .awFont(AwFont.Mono.meta)
                                .foregroundStyle(Color.aw.text)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(
                                    Color.aw.surface.elevated,
                                    in: RoundedRectangle(cornerRadius: 7)
                                )
                                .overlay {
                                    RoundedRectangle(cornerRadius: 7)
                                        .stroke(Color.aw.border, lineWidth: 0.5)
                                }
                                .accessibilityHidden(true)
                                .transition(.opacity)
                        }
                    }
                    .padding(.top, 18)
                    .padding(.trailing, 18)
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: quickRunToast)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: documentTabActions.noticeID)
                .preferredColorScheme(preferredScheme)
                .modifier(AgentPluginUpdateChecks())
                .environment(appSettingsStore)
                .environment(agentPlugins)
                .environment(updateController)
                .environment(documentTabActions)
                .environment(
                    \.workspaceTabActions,
                    WorkspaceTabActions(
                        newShell: openShellTab,
                        newLocalShell: openLocalShellTab,
                        openTerminalBrowser: openTerminalBrowser,
                        openMarkdown: openMarkdownFile,
                        openBranchChanges: showBranchChangesForActivePane,
                        openPullRequest: { openPullRequestForActivePane() },
                        openGitHubIssue: openGitHubIssueForActivePane,
                        toggleCompanion: toggleCompanionTab,
                        closeTerminal: { sessionID, paneID in
                            requestClosePane(paneID, in: sessionID)
                        }
                    )
                )
                // Both reach the document send bar only because `ContentView`
                // re-injects them into the split's pane closures — the split's
                // NSHostingControllers are fresh environment roots.
                .environment(branchChangesCoordinator)
                .environment(remoteMarkdownRefreshCoordinator)
                .environment(RemoteMarkdownFetchProgressCoordinator.shared)
                .environment(
                    \.branchChangesRefresh,
                    BranchChangesRefreshAction {
                        paneID, originatingDocumentID, comparison, expectedAutomaticCacheURL, reportFailure, completion in
                        showBranchChanges(
                            forPane: paneID,
                            originatingDocumentID: originatingDocumentID,
                            comparison: comparison,
                            expectedAutomaticCacheURL: expectedAutomaticCacheURL,
                            reportFailure: reportFailure,
                            completion: completion)
                    }
                )
                .environment(
                    \.remoteMarkdownRefresh,
                    RemoteMarkdownRefreshAction { sessionID, documentID, completion in
                        refreshRemoteMarkdown(
                            sessionID: sessionID,
                            documentID: documentID,
                            completion: completion)
                    }
                )
                .environment(firstRunTourController)
                .appearanceBridge(appSettingsStore)
                .modifier(
                    CaptureOpenWindowAction(action: $openWindowAction) { openWindow in
                        let sectionRequest = settingsSectionRequest
                        terminalBrowserSettings.openSettings = {
                            sectionRequest.request(.browser)
                            openWindow(id: AwesoMuxSceneID.settings)
                        }
                    })
        }
        .windowStyle(.hiddenTitleBar)
        // A stable scene id lets Dock/menu code call `openWindow(id:)`, but it
        // would also make SwiftUI scene restoration durable enough to fight our
        // explicit PrimaryWindowFramePersistence/defaultWindowPlacement policy.
        .restorationBehavior(.disabled)
        // Use SwiftUI's placement hook for both first-launch sizing and our
        // stable manual frame restore. Restoring in `didBecomeKey` races the
        // scene's own late initial placement pass, which can snap the
        // window back to the default size after our `setFrame`.
        .defaultWindowPlacement { _, _ in
            PrimaryWindowFramePersistence.defaultPlacement()
        }
        .windowResizability(.contentMinSize)
        .commands {
            applicationCommands
        }

        Window("Settings", id: AwesoMuxSceneID.settings) {
            AwesoMuxSettingsView()
                .environment(terminalBrowserSettings)
                .environment(agentPlugins)
                .environment(appSettingsStore)
                .environment(localAPIAccessStore)
                .environment(ghosttyRuntime)
                .environment(settingsSectionRequest)
                // Keys pane manages custom command shortcuts.
                .environment(customCommandStore)
                .environment(agentSetupStore)
                // Notifications pane reads/writes per-workspace mute.
                .environment(sessionStore)
                .environment(diagnosticsModel)
                .appearanceBridge(appSettingsStore)
        }
        .defaultSize(AwSettings.preferredWindowSize)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)

    }
}
