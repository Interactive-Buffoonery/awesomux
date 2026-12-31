import AwesoMuxBridgeProtocol
import AwesoMuxLocalAPI
import Foundation
import Observation

extension SessionStore {
    public func setActivePane(id paneID: TerminalPane.ID, in sessionID: TerminalSession.ID) {
        if let position = position(for: sessionID),
            let session = PaneLayoutReducer.setActivePane(
                id: paneID,
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        {
            let previousLayout = mutableGroups[position.groupIndex].sessions[position.sessionIndex].layout
            mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
            if previousLayout != session.layout {
                commit(WorkspaceMutationEffect(needsFullRebuild: true))
            }
        }
        // Re-arm the dwell on focus activation even when the pane was already
        // active (e.g. the window regains key on the active pane) so the active
        // pane's notification still gets the read-then-ack treatment.
        rescheduleAcknowledgementIfSelected(sessionID)
    }

    public func focusPane(
        _ direction: PaneFocusDirection,
        in sessionID: TerminalSession.ID? = nil
    ) {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let session = PaneLayoutReducer.focusPane(
                direction,
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
        rescheduleAcknowledgementIfSelected(sessionID)
    }

    /// Returns `true` only when the active pane actually changed, so callers
    /// (e.g. the VoiceOver announcement) don't signal a move that didn't happen
    /// — the reducer returns nil for an already-active or out-of-range index.
    @discardableResult
    public func focusPane(
        at index: Int,
        in sessionID: TerminalSession.ID? = nil
    ) -> Bool {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let session = PaneLayoutReducer.focusPane(
                at: index,
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return false
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
        rescheduleAcknowledgementIfSelected(sessionID)
        return true
    }

    /// Re-arms the selection dwell after the active pane changes within the
    /// selected workspace. The dwell acks the ACTIVE pane only, so without
    /// re-baselining on the new active pane the pending dwell would bail and the
    /// new pane would stay loud — and focus/mouse activation that routes through
    /// here gets the same 500ms read guard as a workspace selection.
    private func rescheduleAcknowledgementIfSelected(_ sessionID: TerminalSession.ID) {
        guard sessionID == selectedSessionID else { return }
        scheduleAcknowledgementForSelectedSession()
    }

    public func resizeSplit(
        id splitID: TerminalSplit.ID,
        firstFraction: Double,
        in sessionID: TerminalSession.ID? = nil
    ) {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let session = PaneLayoutReducer.resizeSplit(
                id: splitID,
                firstFraction: firstFraction,
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
    }

    /// Returns true for a feasible layout, including a layout already balanced at this size.
    public func balanceSplits(in sessionID: TerminalSession.ID, size: CGSize) -> Bool {
        guard let position = position(for: sessionID) else { return false }
        var session = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        guard let result = session.layout.balancingSplits(in: size) else { return false }
        if result.changed {
            session.layout = result.layout
            mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
        }
        return true
    }

    public func resizeActiveSplit(by delta: Double, in sessionID: TerminalSession.ID? = nil) {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let session = PaneLayoutReducer.resizeActiveSplit(
                by: delta,
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
    }

    @discardableResult
    public func closeActivePane(in sessionID: TerminalSession.ID? = nil) -> TerminalPane.ID? {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            mutableGroups[position.groupIndex].sessions[position.sessionIndex].layout.paneCount > 1,
            case let .pane(closedPaneID) = closePane(
                id: mutableGroups[position.groupIndex].sessions[position.sessionIndex].activePaneID,
                in: sessionID
            )
        else {
            return nil
        }
        return closedPaneID
    }

    @discardableResult
    public func recycleActivePane(in sessionID: TerminalSession.ID? = nil) -> TerminalPane.ID? {
        recycleActivePane(in: sessionID, executionPlan: nil)
    }

    @discardableResult
    public func convertPaneToManagedSSH(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        target: RemoteTarget,
        sessionName: RemoteSessionName? = nil
    ) -> TerminalPane.ID? {
        guard let pane = session(id: sessionID)?.activePane,
            pane.id == paneID,
            pane.executionPlan == .local
        else {
            return nil
        }
        return recycleActivePane(
            in: sessionID,
            executionPlan: .ssh(Self.sshExecution(target: target, sessionName: sessionName))
        )
    }

    /// A named session is remote-owned; an unnamed one is the local-amx default.
    /// Non-optional deliberately: both arms satisfy `SSHExecution`'s invariant
    /// by construction, so an Optional here would be a nil case no caller could
    /// ever reach — the failable init still earns its `?` at the decode seam,
    /// where the input is untrusted JSON rather than these two branches.
    static func sshExecution(
        target: RemoteTarget,
        sessionName: RemoteSessionName?
    ) -> SSHExecution {
        guard let sessionName else {
            return SSHExecution(target: target)
        }
        return SSHExecution(target: target, remoteSessionName: sessionName)
    }

    private func recycleActivePane(
        in sessionID: TerminalSession.ID?,
        executionPlan: PaneExecutionPlan?
    ) -> TerminalPane.ID? {
        guard let sessionID = sessionID ?? selectedSessionID,
            let position = position(for: sessionID),
            let result = PaneLayoutReducer.recycleActivePane(
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex],
                now: Date(),
                executionPlan: executionPlan
            )
        else {
            return nil
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = result.session
        shellActivityReducer.removeDebounce(paneID: result.discardedPaneID)
        shellActivityReducer.removePromptSeen(paneID: result.discardedPaneID)
        runtimeEventReducer.remove(paneID: result.discardedPaneID)
        // Recycle replaces a pane (a structural change), so full rebuild
        // recomputes unreadNotificationTotal from scratch — no separate unread
        // delta is needed here.
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return result.discardedPaneID
    }

    @discardableResult
    public func closePane(
        id paneID: TerminalPane.ID,
        in sessionID: TerminalSession.ID,
        origin: CloseOrigin = .user
    ) -> PaneCloseResult? {
        guard let position = position(for: sessionID),
            let close = PaneLayoutReducer.closePane(
                id: paneID,
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            )
        else {
            return nil
        }

        switch close.result {
        case .session:
            closeSession(id: sessionID, origin: origin)
        case .pane:
            if let session = close.session {
                mutableGroups[position.groupIndex].sessions[position.sessionIndex] = prepareCompanionReturn(
                    from: mutableGroups[position.groupIndex].sessions[position.sessionIndex], to: session
                )
            }
            shellActivityReducer.removePromptSeen(paneID: paneID)
            shellActivityReducer.removeDebounce(paneID: paneID)
            runtimeEventReducer.remove(paneID: paneID)
            commit(WorkspaceMutationEffect(needsFullRebuild: true))
        }

        return close.result
    }

    func prepareCompanionReturn(from source: TerminalSession, to destination: TerminalSession) -> TerminalSession {
        guard let tabID = source.layout.firstDocumentGroup?.companionTab?.document?.id,
            let group = destination.layout.firstDocumentGroup, group.companion == nil, group.tab(id: tabID) != nil,
            beforeCompanionReturns?(source.id, tabID) == true
        else { return destination }
        return PaneLayoutReducer.selectDocumentTab(tabID: tabID, in: destination) ?? destination
    }
}
