import AwesoMuxBridgeProtocol
import Foundation

extension SessionStore {
    /// Native OSC 7 is suggestion-only, never a local cwd or file-read grant.
    @discardableResult
    public func updateNativeRemoteWorkingDirectory(
        sessionID: TerminalSession.ID, originatingPane: TerminalPane, report: String?
    ) -> Bool {
        guard let pane = session(id: sessionID)?.layout.pane(id: originatingPane.id),
            pane.terminalSessionID == originatingPane.terminalSessionID,
            pane.executionPlan == originatingPane.executionPlan,
            pane.remoteHost == originatingPane.remoteHost,
            pane.remoteConnectivityEpoch == originatingPane.remoteConnectivityEpoch
        else { return false }
        let expectedHost = pane.remoteHost ?? pane.executionPlan.remoteTarget?.host
        let directory = expectedHost.flatMap { host in
            report.flatMap {
                RemoteWorkingDirectoryValidator.validatedNativeReport(
                    $0, expectedHost: host, localHostnames: localHostnames)?.directory
            }
        }
        guard pane.remoteWorkingDirectory != directory else { return true }
        return mutatePane(sessionID: sessionID, paneID: pane.id) {
            $0.remoteWorkingDirectory = directory
        }
    }

    /// Applies display-only OSC 7 metadata from a hand-opened SSH terminal.
    /// Returns whether the report was accepted, including an unchanged path.
    @discardableResult
    public func updateObservedRemoteWorkingDirectory(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        terminalSessionID: TerminalSessionID,
        expectedHost: String,
        reportedDirectory: String
    ) -> Bool {
        guard selectedSessionID == sessionID,
            let session = session(id: sessionID), session.activePaneID == paneID,
            let pane = session.layout.pane(id: paneID),
            pane.executionPlan == .local, pane.terminalSessionID == terminalSessionID,
            pane.remoteHost?.caseInsensitiveCompare(expectedHost) == .orderedSame,
            let directory = RemoteWorkingDirectoryValidator.validatedDaemonReportedDirectory(
                reportedDirectory, expectedHost: expectedHost, localHostnames: localHostnames)
        else { return false }
        guard pane.remoteWorkingDirectory != directory else { return true }
        return mutatePane(sessionID: sessionID, paneID: paneID) {
            $0.remoteWorkingDirectory = directory
        }
    }

    /// Applies qualified daemon metadata only while the captured managed pane
    /// still represents the selected connection. The daemon report itself has
    /// no timestamp or connection generation; this remains a cwd suggestion.
    @discardableResult
    public func updateManagedRemoteWorkingDirectory(
        sessionID: TerminalSession.ID,
        originatingPane: TerminalPane,
        reportedDirectory: String
    ) -> Bool {
        guard let target = originatingPane.executionPlan.remoteTarget,
            selectedSessionID == sessionID,
            let session = session(id: sessionID), session.activePaneID == originatingPane.id,
            let pane = session.layout.pane(id: originatingPane.id),
            pane.terminalSessionID == originatingPane.terminalSessionID,
            pane.executionPlan == originatingPane.executionPlan,
            pane.remoteConnectivityEpoch == originatingPane.remoteConnectivityEpoch,
            pane.terminalBackendMetadata == originatingPane.terminalBackendMetadata,
            pane.remoteHost == originatingPane.remoteHost,
            pane.remoteConnectionHealth == originatingPane.remoteConnectionHealth,
            let directory = RemoteWorkingDirectoryValidator.validatedDaemonReportedDirectory(
                reportedDirectory, expectedHost: originatingPane.remoteHost ?? target.host,
                localHostnames: localHostnames)
        else { return false }
        guard pane.remoteWorkingDirectory != directory else { return true }
        return mutatePane(sessionID: sessionID, paneID: pane.id) {
            $0.remoteWorkingDirectory = directory
        }
    }

    public func noteSubmittedCommand(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        command: String,
        submittedFromLocalShell: Bool = false
    ) {
        guard let position = position(for: sessionID) else { return }
        guard
            let session = PaneLayoutReducer.noteSubmittedCommand(
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID,
                command: command,
                submittedFromLocalShell: submittedFromLocalShell
            )
        else {
            return
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
    }

    /// The offer this pane would consume, without consuming it. The caller has
    /// to know which arm it is about to take before it decides to defer: the
    /// sheet-stacking guard is about presenting a sheet, and consuming an
    /// ask-free conversion only to drop it loses the destination for good,
    /// because the pane's `.task(id:)` will not fire again for this identity.
    public func pendingManagedSSHWorkspaceOffer(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> RemoteTarget? {
        guard let pane = session(id: sessionID)?.layout.pane(id: paneID),
            !pane.hasConsumedManagedSSHWorkspaceOffer
        else {
            return nil
        }
        return managedSSHConversionTarget(sessionID: sessionID, paneID: paneID)
    }

    public func consumeManagedSSHWorkspaceOffer(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> RemoteTarget? {
        guard let pane = session(id: sessionID)?.layout.pane(id: paneID),
            !pane.hasConsumedManagedSSHWorkspaceOffer,
            let target = managedSSHConversionTarget(sessionID: sessionID, paneID: paneID),
            mutatePane(
                sessionID: sessionID, paneID: paneID,
                {
                    $0.hasConsumedManagedSSHWorkspaceOffer = true
                })
        else {
            return nil
        }
        return target
    }

    public func managedSSHConversionTarget(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> RemoteTarget? {
        guard let session = session(id: sessionID),
            session.activePaneID == paneID,
            let pane = session.layout.pane(id: paneID),
            pane.executionPlan == .local,
            pane.remoteConnectionHealth == .active
        else {
            return nil
        }
        if pane.remoteHost != nil, let rawTarget = pane.remoteSSHTarget {
            return RemoteTarget(parsing: rawTarget)
        }
        guard pane.hasObservedPendingRemoteSSHProcess,
            let rawTarget = pane.pendingRemoteSSHTarget
        else { return nil }
        return RemoteTarget(parsing: rawTarget)
    }

    /// Best destination to pre-fill for an explicit conversion. A title-confirmed
    /// target wins; an unobserved submitted alias is only a suggestion in the
    /// user-reviewed sheet and never authorizes an automatic conversion.
    public func managedSSHConversionSuggestion(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> RemoteTarget? {
        guard let session = session(id: sessionID),
            session.activePaneID == paneID,
            let pane = session.layout.pane(id: paneID),
            pane.executionPlan == .local
        else {
            return nil
        }
        if pane.remoteConnectionHealth == .active,
            pane.remoteHost != nil,
            let rawTarget = pane.remoteSSHTarget,
            let confirmedTarget = RemoteTarget(parsing: rawTarget)
        {
            return confirmedTarget
        }
        guard let rawTarget = pane.pendingRemoteSSHTarget else {
            return nil
        }
        return RemoteTarget(parsing: rawTarget)
    }

    /// Records that the observed SSH client for a pending target finished
    /// login. Only a titleless connection needs this evidence; a remote title
    /// already confirms the session through `remoteHost`.
    @discardableResult
    public func noteRemoteSSHLoginObserved(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> Bool {
        guard let pane = session(id: sessionID)?.layout.pane(id: paneID),
            pane.executionPlan == .local,
            pane.hasObservedPendingRemoteSSHProcess,
            pane.pendingRemoteSSHTarget != nil,
            !pane.hasObservedRemoteSSHLogin
        else {
            return false
        }
        return mutatePane(sessionID: sessionID, paneID: paneID) {
            $0.hasObservedRemoteSSHLogin = true
        }
    }

    /// Clears runtime remote observations after local process state proves an
    /// ordinary SSH command returned to its shell.
    ///
    /// Returns `true` when this sample newly observed the local `ssh` client
    /// for a pending target. That edge is the aggressive SSH-entry badge wipe:
    /// leftover agent chrome must not ride into the remote session.
    @discardableResult
    public func clearManagedSSHObservationIfExitedToLocalShell(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        liveness: ForegroundProcessLiveness,
        foregroundCommand: String? = nil,
        localShellOwnsTerminal: Bool = false
    ) -> Bool {
        guard let pane = session(id: sessionID)?.layout.pane(id: paneID),
            pane.executionPlan == .local
        else {
            return false
        }

        if pane.pendingRemoteSSHTarget != nil,
            !pane.hasObservedPendingRemoteSSHProcess,
            liveness == .liveCommand || liveness == .bridgedBusy,
            ShellRecognition.normalizedCommandName(foregroundCommand ?? "") == "ssh"
        {
            let changed = mutatePane(sessionID: sessionID, paneID: paneID) {
                $0.hasObservedPendingRemoteSSHProcess = true
            }
            if changed {
                commit(WorkspaceMutationEffect(remotePaneMembership: [paneID: true]))
            }
            return changed
        }

        let pendingProcessReturned =
            pane.hasObservedPendingRemoteSSHProcess
            && (liveness == .idleShell || liveness == .bridged || localShellOwnsTerminal)
        // A bridged idle sample alone can describe wrapped SSH. Require the
        // independently sampled terminal foreground to be a recognized shell.
        let confirmedProcessReturned =
            (localShellOwnsTerminal || liveness == .idleShell
                || (liveness == .bridged
                    && ShellRecognition.isRecognizedShell(foregroundCommand ?? "")))
            && (pane.remoteHost != nil || pane.remoteSSHTarget != nil
                || pane.hasConsumedManagedSSHWorkspaceOffer)
        guard pendingProcessReturned || confirmedProcessReturned else {
            return false
        }

        let changed = mutatePane(sessionID: sessionID, paneID: paneID) { pane in
            pane.remoteFileContext = nil
            pane.remoteHost = nil
            pane.remoteSSHTarget = nil
            pane.pendingRemoteSSHTarget = nil
            pane.hasObservedPendingRemoteSSHProcess = false
            pane.hasObservedRemoteSSHLogin = false
            pane.hasConsumedManagedSSHWorkspaceOffer = false
            pane.remoteWorkingDirectory = nil
            pane.remoteConnectionHealth = .active
            pane.remoteForegroundLivenessSnapshot = nil
        }
        guard changed else { return false }
        commit(WorkspaceMutationEffect(remotePaneMembership: [paneID: false]))
        return false
    }

    /// Revokes cached and in-flight remote evidence without inferring an SSH
    /// failure from a machine-wide wake or network-path change.
    public func invalidateRemoteConnectivityEvidence() {
        var affectedSessionIDs: Set<TerminalSession.ID> = []
        for groupIndex in mutableGroups.indices {
            for sessionIndex in mutableGroups[groupIndex].sessions.indices {
                let result = mutableGroups[groupIndex].sessions[sessionIndex].layout
                    .invalidatingRemoteConnectivityEvidence()
                guard result.didChange else { continue }
                mutableGroups[groupIndex].sessions[sessionIndex].layout = result.layout
                affectedSessionIDs.insert(mutableGroups[groupIndex].sessions[sessionIndex].id)
            }
        }
        if !affectedSessionIDs.isEmpty {
            commit(WorkspaceMutationEffect(riskSessionIDs: affectedSessionIDs))
        }
    }

    public func markRemotePanesPossiblyStale() {
        guard !index.remotePaneIDs.isEmpty else {
            return
        }

        for groupIndex in mutableGroups.indices {
            for sessionIndex in mutableGroups[groupIndex].sessions.indices {
                let result = mutableGroups[groupIndex].sessions[sessionIndex].layout
                    .markingRemotePanesPossiblyStale()
                guard result.didChange else {
                    continue
                }
                mutableGroups[groupIndex].sessions[sessionIndex].layout = result.layout
            }
        }
    }
}
