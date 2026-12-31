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
    func requestRenameSelectedWorkspace() {
        guard let session = selectedWorkspaceActionSession() else {
            return
        }

        requestRenameWorkspace(session)
    }

    func selectedWorkspaceActionSession() -> TerminalSession? {
        guard let session = sessionStore.selectedSession else { return nil }
        return workspaceActionSession(session)
    }

    func workspaceActionSession(_ source: TerminalSession) -> TerminalSession {
        var session = source
        session.title = sessionStore.sidebarResolvedTitle(for: session.id) ?? session.displayTitle()
        return session
    }

    func requestRenameWorkspace(_ session: TerminalSession) {
        guard !isAnySheetPresented else {
            return
        }
        guard let currentSession = sessionStore.session(id: session.id) else {
            return
        }

        workspaceEditRequest = WorkspaceEditRequest(
            id: session.id,
            title: currentSession.title,
            field: .title
        )
    }

    func requestSetWorkspaceEmoji(_ session: TerminalSession) {
        guard !isAnySheetPresented, let current = sessionStore.session(id: session.id) else { return }
        workspaceEditRequest = WorkspaceEditRequest(id: current.id, title: current.title, field: .emoji)
    }

    func requestRenameActivePane() {
        guard !isAnySheetPresented,
            let session = sessionStore.selectedSession,
            session.layout.paneCount > 1,
            let pane = session.activePane
        else {
            return
        }
        paneEditRequest = PaneEditRequest(
            sessionID: session.id,
            paneID: pane.id,
            currentTitle: pane.title,
            isUserEdited: pane.isTitleUserEdited
        )
    }

    func requestResetActivePaneTitle() {
        guard let session = sessionStore.selectedSession,
            session.layout.paneCount > 1,
            let pane = session.activePane,
            pane.isTitleUserEdited
        else {
            return
        }
        sessionStore.resetPaneTitle(sessionID: session.id, paneID: pane.id)
    }

    func requestNewWorkspaceGroup() {
        guard !isAnySheetPresented else {
            return
        }

        workspaceGroupCreateRequest = WorkspaceGroupCreateRequest()
    }

    func requestNewRemoteWorkspaceGroup() {
        guard !isAnySheetPresented else {
            return
        }

        remoteWorkspaceGroupCreateRequest = RemoteWorkspaceGroupCreateRequest()
    }

    func requestConnectViaSSH(_ requestedGroup: SessionGroup? = nil) {
        guard !isAnySheetPresented else { return }
        let group =
            requestedGroup
            ?? SSHWorkspaceGroupTargeting.resolve(
                groups: sessionStore.groups,
                selectedSessionID: sessionStore.selectedSessionID,
                defaultGroupName: appSettingsStore.workspaces.value.defaultGroup
            )
        guard let group else { return }
        sshWorkspaceConnectRequest = SSHWorkspaceConnectRequest(
            initialDestination: nil,
            origin: .explicitConnection,
            action: .addToGroup(id: group.id, name: group.name)
        )
    }

    func requestManagedSSHWorkspaceOffer(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) {
        // Resolve against a peek, so the sheet-stacking guard below can apply
        // to the arm that actually presents a sheet. Bailing before the consume
        // used to drop an ask-free conversion whenever any unrelated sheet was
        // open, permanently — the pane's `.task(id:)` does not fire again for
        // the same identity.
        let pendingEffect = ManagedSSHOfferEffect.resolve(
            target: sessionStore.pendingManagedSSHWorkspaceOffer(
                sessionID: sessionID,
                paneID: paneID
            ),
            config: appSettingsStore.workspaces.value
        )
        if pendingEffect == .doNothing || (pendingEffect == .present && isAnySheetPresented) {
            return
        }
        let pane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID)
        let hasConfirmedRemoteTitle = pane?.remoteHost != nil && pane?.remoteSSHTarget != nil
        // A foreground SSH client can still be asking for authentication.
        // Keep terminal focus until a remote title or an explicit user action.
        // Deferring leaves the offer unconsumed. A confirmed title changes
        // managedSSHOfferIdentity; title-less hosts use Make Active Pane Managed.
        if !hasConfirmedRemoteTitle {
            if pendingEffect == .present { return }
            if pendingEffect == .convert(sessionName: nil),
                !appSettingsStore.terminal.value.commandBridgeEnabled
            {
                return
            }
        }
        guard
            let target = sessionStore.consumeManagedSSHWorkspaceOffer(
                sessionID: sessionID,
                paneID: paneID
            )
        else { return }

        ManagedSSHOfferEnactor.enact(
            pendingEffect,
            convert: { sessionName in
                reconnectPaneAsManagedSSH(
                    sessionID: sessionID,
                    paneID: paneID,
                    target: target,
                    sessionName: sessionName
                )
            },
            present: {
                guard hasConfirmedRemoteTitle else { return }
                sshWorkspaceConnectRequest = SSHWorkspaceConnectRequest.automaticOffer(
                    sessionID: sessionID,
                    paneID: paneID,
                    target: target
                )
            },
            confirm: {
                announceManagedSSHConversion(target: target)
            }
        )
    }

    /// The notice's explicit action opens the same choices as the automatic
    /// offer, including remembering the answer for this host.
    func requestManagedSSHConnectionFromNotice(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) {
        guard !isAnySheetPresented,
            let target = sessionStore.consumeManagedSSHWorkspaceOffer(
                sessionID: sessionID,
                paneID: paneID
            )
        else { return }
        sshWorkspaceConnectRequest = SSHWorkspaceConnectRequest.automaticOffer(
            sessionID: sessionID,
            paneID: paneID,
            target: target
        )
    }

    /// The conversion discards the pane's surface and its scrollback, and the
    /// Path Bar looks identical afterwards because the pane was already showing
    /// a remote host. Without this the only notification of any of that was an
    /// assistive-technology announcement — a VoiceOver user got a sentence
    /// nobody else did, and the sighted user just watched their terminal blink.
    private func announceManagedSSHConversion(target: RemoteTarget) {
        // Deliberately not "Connected": `convertPaneToManagedSSH` swaps the
        // pane's execution plan and recycles it, and the `ssh` child spawns
        // afterwards. Nothing has been dialled yet, so a failed connection
        // would have been preceded by an announcement claiming success.
        let message = String(
            localized: "Reconnecting as a managed workspace. The previous shell and its scrollback were replaced.",
            comment: "Notice shown when an SSH pane is reconnected as managed without asking"
        )
        quickRunToast = QuickRunToast(
            id: UUID(),
            command: target.sshDestination,
            output: message,
            state: .notice(
                kicker: String(
                    localized: "Managed",
                    comment: "Kicker on the notice shown when an SSH pane becomes a managed workspace"
                )
            )
        )
        scheduleQuickRunToastDismissal(id: quickRunToast?.id ?? UUID())
        TerminalAccessibilityAnnouncer.announce(
            "\(target.sshDestination). \(message)",
            priority: .high
        )
    }

    /// Converts the pane in place and discards its old surface so the managed
    /// replacement can attach. Returns false when the pane or its workspace is
    /// gone, or local-amx persistence requires the command bridge but it is off.
    ///
    /// Require an explicit `sessionName` to prevent silently choosing the wrong
    /// session owner when a caller omits the argument.
    func reconnectPaneAsManagedSSH(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        target: RemoteTarget,
        sessionName: RemoteSessionName?
    ) -> Bool {
        // Local-amx persistence needs the command bridge, and this refuses to
        // turn it on. It is a global setting governing how every pane in the
        // app is spawned and whether shells outlive their pane, so a
        // preference remembered for one destination is not consent to change
        // it — least of all silently, over a decline the user made later in
        // Settings. Refusing routes the ask-free path back to the prompt,
        // whose button says "Enable and Reconnect" and asks properly.
        // Remote-owned sessions use a carrier independently of the bridge toggle.
        if sessionName == nil, !appSettingsStore.terminal.value.commandBridgeEnabled {
            return false
        }
        guard
            let discardedPaneID = sessionStore.convertPaneToManagedSSH(
                sessionID: sessionID,
                paneID: paneID,
                target: target,
                sessionName: sessionName
            )
        else { return false }
        ghosttyRuntime.discardSurface(for: discardedPaneID)
        return true
    }

    func canMakeWorkspaceManaged(_ session: TerminalSession) -> Bool {
        guard !isAnySheetPresented,
            sessionStore.selectedSessionID == session.id
        else {
            return false
        }
        return sessionStore.managedSSHConversionSuggestion(
            sessionID: session.id,
            paneID: session.activePaneID
        ) != nil
    }

    func requestManagedSSHWorkspaceConversion(_ session: TerminalSession? = nil) {
        guard !isAnySheetPresented,
            let request = SSHWorkspaceConnectRequest.managedConversion(
                sessionStore: sessionStore,
                sessionID: session?.id
            )
        else {
            return
        }
        sshWorkspaceConnectRequest = request
    }

    func requestRenameWorkspaceGroup(_ group: SessionGroup) {
        guard !isAnySheetPresented else {
            return
        }

        workspaceGroupRenameRequest = WorkspaceGroupRenameRequest(
            id: group.id,
            name: group.name
        )
    }

    var hasMissionControlWorkspaces: Bool {
        sessionStore.groups.contains(where: { !$0.sessions.isEmpty })
    }

    func presentMissionControl() {
        guard !isAnySheetPresented, NSApp.awesoMuxPrimaryContentWindow != nil,
            hasMissionControlWorkspaces
        else { return }
        appDelegate.surfacePrimaryWindow()
        missionControlTarget = nil
        missionControlPresented = true
    }

    func finishMissionControl() {
        if !isAnySheetPresented, let target = missionControlTarget {
            if !focusTerminalPane(sessionID: target.session, paneID: target.pane) {
                TerminalAccessibilityAnnouncer.announce(String(localized: "That pane is no longer available."))
            }
        }
        missionControlTarget = nil
        handleRequestSheetDismiss()
    }

    func requestQuickSettings() {
        guard !isAnySheetPresented else {
            return
        }

        quickSettingsRequest = QuickSettingsRequest()
    }
}
