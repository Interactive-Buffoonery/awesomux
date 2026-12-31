import AwesoMuxBridgeProtocol
import AwesoMuxLocalAPI
import Foundation
import Observation

extension SessionStore {
    @discardableResult
    public func addSession(
        title: String? = nil,
        workingDirectory: String? = nil,
        agentKind: AgentKind = .shell,
        groupName: String = "awesoMux",
        executionPlan: PaneExecutionPlan? = nil,
        select: Bool = true
    ) -> TerminalSession.ID {
        let sessionID = WorkspaceTreeReducer.addSession(
            to: &mutableGroups,
            selectedSession: selectedSession,
            title: title,
            workingDirectory: workingDirectory,
            agentKind: agentKind,
            groupName: groupName,
            executionPlan: executionPlan
        )
        commit(
            WorkspaceMutationEffect(
                needsFullRebuild: true,
                selection: select ? .set(sessionID) : .unchanged
            )
        )
        return sessionID
    }

    public func insertSession(
        _ session: TerminalSession,
        groupName: String,
        select: Bool = true
    ) {
        WorkspaceTreeReducer.insertSession(
            session,
            into: &mutableGroups,
            groupName: groupName
        )
        if select {
            commit(
                WorkspaceMutationEffect(
                    needsFullRebuild: true,
                    selection: .set(session.id)
                )
            )
        } else {
            commit(WorkspaceMutationEffect(needsFullRebuild: true))
        }
    }

    @discardableResult
    public func addSSHSession(
        target: RemoteTarget,
        toGroupID groupID: SessionGroup.ID,
        sessionName: RemoteSessionName? = nil
    ) -> TerminalSession.ID? {
        let execution = Self.sshExecution(target: target, sessionName: sessionName)
        guard
            let sessionID = WorkspaceTreeReducer.addSession(
                to: &mutableGroups,
                selectedSession: selectedSession,
                title: nil,
                workingDirectory: nil,
                groupID: groupID,
                executionPlan: .ssh(execution)
            )
        else { return nil }
        commit(WorkspaceMutationEffect(needsFullRebuild: true, selection: .set(sessionID)))
        return sessionID
    }

    @discardableResult
    public func addLocalSession(
        title: String?,
        workingDirectory: String,
        toGroupID groupID: SessionGroup.ID
    ) -> TerminalSession.ID? {
        guard
            let sessionID = WorkspaceTreeReducer.addSession(
                to: &mutableGroups,
                selectedSession: selectedSession,
                title: title,
                workingDirectory: workingDirectory,
                groupID: groupID,
                executionPlan: .local
            )
        else { return nil }
        commit(WorkspaceMutationEffect(needsFullRebuild: true, selection: .set(sessionID)))
        return sessionID
    }

    @discardableResult
    public func addWorkspaceGroup(
        named rawGroupName: String,
        workingDirectory: String? = nil,
        agentKind: AgentKind = .shell
    ) -> TerminalSession.ID? {
        guard
            let sessionID = WorkspaceTreeReducer.addWorkspaceGroup(
                to: &mutableGroups,
                selectedSession: selectedSession,
                named: rawGroupName,
                workingDirectory: workingDirectory,
                agentKind: agentKind
            )
        else {
            return nil
        }
        commit(
            WorkspaceMutationEffect(
                needsFullRebuild: true,
                selection: .set(sessionID)
            )
        )
        return sessionID
    }

    public func containsGroup(named rawGroupName: String) -> Bool {
        WorkspaceTreeReducer.containsGroup(in: mutableGroups, named: rawGroupName)
    }

    @discardableResult
    public func renameGroup(id groupID: SessionGroup.ID, to rawGroupName: String) -> Bool {
        guard let previousName = mutableGroups.first(where: { $0.id == groupID })?.name else {
            return false
        }
        // No commit: name change doesn't affect positions, panes,
        // unread, risk, or pins — no derived-cache repair.
        guard WorkspaceTreeReducer.renameGroup(in: &mutableGroups, id: groupID, to: rawGroupName) else {
            return false
        }
        guard mutableGroups.first(where: { $0.id == groupID })?.name != previousName else {
            return true
        }
        registerUndo(
            actionName: String(
                localized: "Rename Group",
                comment: "Undo action for renaming a workspace group."
            )
        ) { target in
            target.renameGroup(id: groupID, to: previousName)
        }
        return true
    }

    @discardableResult
    public func setGroupColor(
        id groupID: SessionGroup.ID,
        color: WorkspaceGroupColor?
    ) -> Bool {
        guard let group = mutableGroups.first(where: { $0.id == groupID }) else {
            return false
        }
        let previousColor = group.color
        // Non-structural: color change doesn't affect positions, panes, or unread.
        guard WorkspaceTreeReducer.setGroupColor(in: &mutableGroups, id: groupID, color: color) else {
            return false
        }
        guard mutableGroups.first(where: { $0.id == groupID })?.color != previousColor else {
            return true
        }
        registerUndo(
            actionName: String(
                localized: "Set Group Color",
                comment: "Undo action for changing a workspace group color."
            )
        ) { target in
            target.setGroupColor(id: groupID, color: previousColor)
        }
        return true
    }

    /// Create a group whose default and seed pane use `target`.
    /// Mirrors `addWorkspaceGroup`.
    @discardableResult
    public func createRemoteWorkspaceGroup(
        named rawGroupName: String,
        target: RemoteTarget
    ) -> TerminalSession.ID? {
        let seeded = WorkspaceTreeReducer.addWorkspaceGroup(
            to: &mutableGroups,
            selectedSession: selectedSession,
            named: rawGroupName,
            workingDirectory: nil,
            agentKind: .shell,
            remote: target
        )
        guard let seeded else { return nil }
        commit(
            WorkspaceMutationEffect(
                needsFullRebuild: true,
                selection: .set(seeded)
            )
        )
        return seeded
    }

    /// The active pane's declared SSH target, if any. Read-only — no publish.
    /// Used by the bridge spawn path to decide ssh-vs-local-shell.
    public func remoteTarget(forSessionID id: TerminalSession.ID) -> RemoteTarget? {
        guard let position = position(for: id) else { return nil }
        let session = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        return session.activePane?.executionPlan.remoteTarget
    }
}
