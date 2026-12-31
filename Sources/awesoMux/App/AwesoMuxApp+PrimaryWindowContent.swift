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
    func primaryWindowContent(
        sshFeaturesBinding: Binding<RemoteAdditionalSSHFeaturesSheetPresenter.Request?>
    ) -> some View {
        primaryWorkspaceContent
            .sheet(
                item: sshFeaturesBinding,
                onDismiss: {
                    sshFeaturesPresenter.presentationDidDismiss()
                    handleRequestSheetDismiss()
                },
                content: { request in
                    RemoteAdditionalSSHFeaturesSheet(
                        request: request,
                        onContinue: {
                            sshFeaturesPresenter.choose(
                                requestID: request.id,
                                install: false
                            )
                        },
                        onInstall: {
                            sshFeaturesPresenter.choose(
                                requestID: request.id,
                                install: true
                            )
                        }
                    )
                    .environment(appSettingsStore)
                    .onAppear { activeSheetDidPresent = true }
                })
    }

    private var primaryWorkspaceContent: some View {
        // Chained `let` sub-expressions keep this modifier chain within the Swift
        // type-checker's budget.
        //
        // Any future animation in this root view should check
        // `@Environment(\.accessibilityReduceMotion)` before animating.
        let hasBlockingRecoveryWarning = recoveryWarning?.preventsInitialSave == true
        return ContentView(
            sessionStore: sessionStore,
            primaryPaneTree: primaryPaneTree,
            ghosttyRuntime: ghosttyRuntime,
            floatingPanelController: floatingPanelController,
            onCloseWorkspace: closeWorkspace,
            onClearWorkspace: clearWorkspace,
            onCloseWorkspaceGroup: closeWorkspaceGroup,
            onRenameWorkspace: requestRenameWorkspace,
            onSetWorkspaceEmoji: requestSetWorkspaceEmoji,
            onRemoveWorkspaceEmoji: { sessionStore.setWorkspaceEmoji(id: $0.id, emoji: nil) },
            onRenameWorkspaceGroup: requestRenameWorkspaceGroup,
            onNewWorkspaceGroup: requestNewWorkspaceGroup,
            onConnectViaSSH: { group in requestConnectViaSSH(group) },
            canMakeWorkspaceManaged: canMakeWorkspaceManaged,
            onMakeWorkspaceManaged: { requestManagedSSHWorkspaceConversion($0) },
            onManagedSSHWorkspaceOffer: requestManagedSSHWorkspaceOffer,
            onManageSSHConnection: requestManagedSSHConnectionFromNotice,
            onReopenClosedWorkspace: reopenMostRecentlyClosedWorkspace,
            hasRecoveryWarning: recoveryWarning != nil,
            recoveryReplacementIndicatorState: RecoveryReplacementIndicatorState.resolve(
                hasWarning: recoveryWarning != nil,
                isReplacing: isRecoveryReplacementInProgress,
                didSucceed: recoveryReplacementSuccessID != nil
            ),
            onReviewRecoveryWarning: reviewRecoveryWarning,
            hasSessionSaveFailure: sessionSaveFailure != nil || hasBlockingRecoveryWarning,
            hasBlockingRecoveryWarning: hasBlockingRecoveryWarning,
            onRetrySessionSave: {
                if hasBlockingRecoveryWarning {
                    reviewRecoveryWarning()
                } else {
                    saveSessionIfRestoreEnabled()
                }
            },
            onOpenQuickSettings: requestQuickSettings,
            onOpenAgentSettings: { openSettingsWindow(section: .agents) },
            onShowWelcomeTour: { firstRunTourController.show() },
            onToggleCommandPalette: toggleCommandPalette,
            onOpenSelectedWorkspaceInIDE: { openSelectedWorkspaceInIDE() },
            onOpenSelectedWorkspaceInIDEWithApp: IDEOpener.open,
            onTerminalFooterHeightChange: { height in
                popUpTerminalController.updateBottomInset(height)
            },
            onFocusAgentPane: focusAgentPane,
            onFocusActiveTerminal: focusActiveTerminal,
            sidebarPresentationCommandMailbox: sidebarPresentationCommandMailbox,
            sidebarWidthToggleRequestID: sidebarWidthToggleRequestID,
            onSidebarPresentationCommandAcknowledged: { commandID in
                sidebarPresentationCommandMailbox.acknowledge(id: commandID)
            },
            onSidebarPersistentVisibilityChange: { hidden in
                isSidebarPersistentlyHidden = hidden
            }
        )
        .frame(
            minWidth: ContentView.minimumWindowWidth,
            minHeight: ContentView.minimumWindowHeight
        )
        .sheet(item: $terminalBrowserSettings.setupRequest) { request in
            TerminalBrowserSetupSheet(
                model: terminalBrowserSettings,
                cancel: {
                    if terminalBrowserSettings.setupRequest?.id == request.id {
                        terminalBrowserSettings.setupRequest = nil
                    }
                },
                enabled: { terminalBrowserSettings.completeSetup(id: request.id) }
            )
            .environment(appSettingsStore)
            .onChange(of: request.source(in: sessionStore) != nil, initial: true) { _, exists in
                if !exists, terminalBrowserSettings.setupRequest?.id == request.id {
                    terminalBrowserSettings.setupRequest = nil
                }
            }
        }
        .sheet(item: $workspaceEditRequest, onDismiss: handleRequestSheetDismiss) { request in
            Group {
                switch request.field {
                case .emoji:
                    WorkspaceEmojiSheet(
                        title: request.title,
                        emoji: sessionStore.session(id: request.id)?.emoji,
                        onCancel: { workspaceEditRequest = nil },
                        onSave: { emoji in
                            sessionStore.setWorkspaceEmoji(id: request.id, emoji: emoji)
                            workspaceEditRequest = nil
                        }
                    )
                case .title:
                    WorkspaceEditSheet(
                        title: request.title,
                        onCancel: { workspaceEditRequest = nil },
                        onSave: { title in
                            sessionStore.renameSession(id: request.id, title: title)
                            workspaceEditRequest = nil
                        }
                    )
                }
            }
            .onAppear { activeSheetDidPresent = true }
        }
        .sheet(item: $paneEditRequest, onDismiss: handleRequestSheetDismiss) { request in
            PaneEditSheet(
                title: request.currentTitle,
                canReset: request.isUserEdited,
                onCancel: { paneEditRequest = nil },
                onReset: {
                    sessionStore.resetPaneTitle(
                        sessionID: request.sessionID,
                        paneID: request.paneID
                    )
                    paneEditRequest = nil
                },
                onSave: { newTitle in
                    sessionStore.renamePane(
                        sessionID: request.sessionID,
                        paneID: request.paneID,
                        title: newTitle
                    )
                    paneEditRequest = nil
                }
            )
            .onAppear { activeSheetDidPresent = true }
        }
        .sheet(item: $workspaceGroupCreateRequest, onDismiss: handleRequestSheetDismiss) { _ in
            WorkspaceGroupCreateSheet(
                existingGroupNames: sessionStore.groups.map(\.name),
                onCancel: {
                    workspaceGroupCreateRequest = nil
                },
                onCreate: { groupName in
                    guard sessionStore.addWorkspaceGroup(named: groupName) != nil else {
                        return
                    }
                    appDelegate.surfacePrimaryWindow()
                    workspaceGroupCreateRequest = nil
                }
            )
            .onAppear { activeSheetDidPresent = true }
        }
        .sheet(item: $remoteWorkspaceGroupCreateRequest, onDismiss: handleRequestSheetDismiss) { _ in
            RemoteWorkspaceGroupCreateSheet(
                existingGroupNames: sessionStore.groups.map(\.name),
                onCancel: {
                    remoteWorkspaceGroupCreateRequest = nil
                },
                onCreate: { name, target in
                    let groupName = name.isEmpty ? target.host : name
                    guard sessionStore.createRemoteWorkspaceGroup(named: groupName, target: target) != nil else {
                        return
                    }
                    appDelegate.surfacePrimaryWindow()
                    remoteWorkspaceGroupCreateRequest = nil
                }
            )
            .onAppear { activeSheetDidPresent = true }
        }
        .sheet(item: $sshWorkspaceConnectRequest, onDismiss: handleRequestSheetDismiss) { request in
            SSHWorkspaceConnectSheet(
                groupName: request.action.groupName,
                initialDestination: request.initialDestination,
                origin: request.origin,
                openSessions: sessionStore.groups.flatMap(\.sessions).flatMap(\.panes)
                    .compactMap { $0.executionPlan.remoteOwnedExecution },
                onCancel: { sshWorkspaceConnectRequest = nil },
                onConnect: { execution in
                    switch request.action {
                    case .convertPane(let sessionID, let paneID):
                        guard
                            reconnectPaneAsManagedSSH(
                                sessionID: sessionID,
                                paneID: paneID,
                                target: execution.target,
                                sessionName: execution.sessionName
                            )
                        else { return false }
                    case .addToGroup(let groupID, _):
                        guard
                            sessionStore.addSSHSession(
                                target: execution.target,
                                toGroupID: groupID,
                                sessionName: execution.sessionName
                            ) != nil
                        else { return false }
                    }
                    appDelegate.surfacePrimaryWindow()
                    sshWorkspaceConnectRequest = nil
                    return true
                }
            )
            .onAppear { activeSheetDidPresent = true }
        }
        .sheet(item: $workspaceGroupRenameRequest, onDismiss: handleRequestSheetDismiss) { request in
            WorkspaceGroupRenameSheet(
                groupName: request.name,
                existingGroups: sessionStore.groups.map { ($0.id, $0.name) },
                currentGroupID: request.id,
                onCancel: {
                    workspaceGroupRenameRequest = nil
                },
                onSave: { groupName in
                    guard sessionStore.renameGroup(id: request.id, to: groupName) else {
                        return
                    }
                    workspaceGroupRenameRequest = nil
                }
            )
            .onAppear { activeSheetDidPresent = true }
        }
        .sheet(item: $projectTranscriptBrowserRequest, onDismiss: handleRequestSheetDismiss) { request in
            AgentProjectTranscriptBrowser(
                projectDirectory: URL(fileURLWithPath: request.context.directory),
                roots: request.roots,
                onCancel: { projectTranscriptBrowserRequest = nil },
                onOpen: { entry in openProjectTranscript(entry, request: request) }
            )
            .onAppear { activeSheetDidPresent = true }
        }
        .onChange(of: projectTranscriptBrowserContext) { _, context in
            projectTranscriptOpenTask?.cancel()
            projectTranscriptFocusIntent?.cancel()
            projectTranscriptFocusIntent = nil
            projectTranscriptRenderGate.invalidate()
            if projectTranscriptBrowserRequest?.context != context {
                projectTranscriptBrowserRequest = nil
            }
        }
        .sheet(isPresented: $missionControlPresented, onDismiss: finishMissionControl) {
            MissionControlView(
                groups: sessionStore.groups,
                selectedSessionID: sessionStore.selectedSessionID,
                onSelectPane: { session, pane in
                    missionControlTarget = (session, pane)
                    missionControlPresented = false
                },
                onDismiss: { missionControlPresented = false }
            )
            .frame(
                width: min(900, NSApp.awesoMuxPrimaryContentWindow?.frame.width ?? 720),
                height: min(620, (NSApp.awesoMuxPrimaryContentWindow?.frame.height ?? 640) - 80)
            )
            .appearanceBridge(appSettingsStore)
            .liveTitleChannels(from: sessionStore)
            .onAppear { activeSheetDidPresent = true }
        }
        .sheet(item: $quickSettingsRequest, onDismiss: handleRequestSheetDismiss) { _ in
            QuickSettingsSheet()
                .environment(appSettingsStore)
                .appearanceBridge(appSettingsStore)
                .onAppear { activeSheetDidPresent = true }
        }
        .sheet(item: $remoteMarkdownPathOpenRequest, onDismiss: handleRequestSheetDismiss) {
            request in
            RemoteMarkdownPathOpenSheet(
                target: request.target,
                initialPath: remoteMarkdownTypedPathHistory.lastPath(for: request.target) ?? "",
                isOriginCurrent: {
                    guard let origin = request.origin else { return false }
                    return RemoteMarkdownReadRouting.current(origin, store: sessionStore) == origin
                },
                onCancel: { remoteMarkdownPathOpenRequest = nil },
                onOpen: { path in
                    let sessionID = request.sessionID
                    let paneID = request.associatedPaneID
                    let target = request.target
                    // Remember the attempt before fetching: a failed fetch
                    // dismisses the sheet, and the next ⌘O prefills this
                    // path so a near-miss needs an edit, not a retype.
                    remoteMarkdownTypedPathHistory.remember(path, for: target)
                    // Freeze origin + overlay pin from submit-time context,
                    // then begin (first-waiter + chrome) before dismiss so
                    // a coalesced waiter cannot sneak in as first. Immediate
                    // AX post while the sheet is still up — the async hop
                    // in announceRemoteMarkdownLoading can lose the cue
                    // once dismiss starts on this turn.
                    let session = sessionStore.session(id: sessionID)
                    let origin =
                        session.map(RemoteMarkdownTypedPathOpen.fetchProgressOrigin(for:))
                        ?? .document
                    let overlayIdentity =
                        session.flatMap(RemoteMarkdownTypedPathOpen.overlayIdentity(for:))
                    guard
                        let preparedOpen = RemoteMarkdownTypedPathOpen.prepareLoadingIfValid(
                            typedPath: path,
                            target: target,
                            sessionID: sessionID,
                            sessionStore: sessionStore,
                            capturedOrigin: request.origin,
                            origin: origin,
                            overlayIdentity: overlayIdentity
                        )
                    else {
                        remoteMarkdownPathOpenRequest = nil
                        return
                    }
                    remoteMarkdownPathOpenRequest = nil
                    Task { @MainActor in
                        guard
                            let tabID = await RemoteMarkdownTypedPathOpen.open(
                                typedPath: path,
                                target: target,
                                in: sessionID,
                                associatedWith: paneID,
                                sessionStore: sessionStore,
                                preparedOpen: preparedOpen
                            )
                        else { return }
                        documentTabActions.requestFocus(for: tabID, in: sessionID)
                    }
                }
            )
            .onAppear { activeSheetDidPresent = true }
        }
    }
}
