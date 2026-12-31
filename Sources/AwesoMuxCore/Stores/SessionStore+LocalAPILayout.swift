import AwesoMuxLocalAPI
import Foundation
import UnicodeHygiene

/// A validated local API target and the workspace and pane used to resolve it.
public struct ResolvedLocalAPIPane: Sendable {
    public let workspace: TerminalSession
    public let pane: TerminalPane
    public let target: LocalAPIPane
}

public extension SessionStore {
    func localAPILayoutResponse(
        _ request: LocalAPIRequest,
        instance: UUID,
        lease: LocalAPIAuthorizationLease,
        didSplit: (UUID, UUID) -> Void = { _, _ in },
        didClose: (UUID, TerminalSession?) -> Void = { _, _ in }
    ) -> LocalAPIResponse {
        do {
            guard let operation = LocalAPIOperation(rawValue: request.operation), operation.isLayout else {
                throw LocalAPIError.unsupportedOperation
            }
            guard !Task.isCancelled else { throw LocalAPIError.cancelled }
            guard lease.allows(operation: operation) else { throw LocalAPIError.permissionDenied }
            let previousSelectionRevision = selectionRevision
            bindLocalAPIInstance(instance)
            var panes: [LocalAPIPane]?
            var pane: LocalAPIPane?
            if operation == .create {
                try validateLocalAPIName(request.name)
                let workspaceID = addSession(workingDirectory: "~", executionPlan: .local, select: false)
                guard let paneID = session(id: workspaceID)?.activePaneID else { throw LocalAPIError.staleTarget }
                pane = try nameLocalAPIPane(paneID, workspaceID: workspaceID, name: request.name)
            } else {
                if operation == .list {
                    panes = try localAPIWorkspaces(lease.statusScope).flatMap { workspace in
                        try workspace.panes.filter { !$0.isBrowser }.map { try localAPIPane($0, workspaceID: workspace.id) }
                    }
                } else {
                    pane = try mutateLocalAPIPane(
                        scope: lease.statusScope,
                        operation: operation, request: request, didSplit: didSplit, didClose: didClose
                    )
                }
            }
            if selectionRevision != previousSelectionRevision {
                localAPISelectionRevision = selectionRevision
            }
            return LocalAPIResponse(
                requestID: request.requestID, profile: request.profile, appInstanceID: instance,
                capturedAt: Date(), panes: panes, pane: pane
            )
        } catch {
            return LocalAPIResponse(requestID: request.requestID, error: error as? LocalAPIError ?? .transportFailure)
        }
    }

    func resolveLocalAPIPane(
        _ request: LocalAPIRequest, scope: LocalAPITargetScope, matching expectedTarget: LocalAPIPane? = nil
    ) throws -> ResolvedLocalAPIPane {
        let match: (TerminalSession, TerminalPane)
        // UUID revalidation normally needs only the expected workspace. Keep
        // scoped matching for names and duplicate IDs, including restored data.
        if let paneID = request.paneID, let expectedTarget,
            !index.duplicatePaneIDs.contains(paneID),
            !index.duplicateSessionIDs.contains(expectedTarget.workspaceID)
        {
            guard paneID == expectedTarget.paneID, scope.allows(workspaceID: expectedTarget.workspaceID),
                let expectedWorkspace = session(id: expectedTarget.workspaceID),
                let currentPane = expectedWorkspace.layout.pane(id: paneID), !currentPane.isBrowser
            else { throw LocalAPIError.staleTarget }
            match = (expectedWorkspace, currentPane)
        } else {
            let nameKey = request.targetName.map(Self.localAPINameKey)
            let matches = localAPIWorkspaces(scope).flatMap { workspace in
                workspace.panes.filter { pane in
                    guard !pane.isBrowser else { return false }
                    if let paneID = request.paneID { return pane.id == paneID }
                    return pane.isTitleUserEdited && Self.localAPINameKey(pane.title) == nameKey
                }.map { (workspace, $0) }
            }
            guard let first = matches.first else { throw LocalAPIError.notFound }
            guard matches.count == 1 else { throw LocalAPIError.ambiguous }
            match = first
        }

        let (workspace, pane) = match
        let target = try localAPIPane(pane, workspaceID: workspace.id)
        if let expectedTarget,
            target.paneID != expectedTarget.paneID || target.workspaceID != expectedTarget.workspaceID
        {
            throw LocalAPIError.staleTarget
        }
        // A Control read can intentionally replace restored shell metadata on creation.
        if let version = expectedTarget?.targetVersion ?? request.targetVersion, version != target.targetVersion {
            throw LocalAPIError.staleTarget
        }
        return ResolvedLocalAPIPane(workspace: workspace, pane: pane, target: target)
    }

    private func localAPIWorkspaces(_ scope: LocalAPITargetScope) -> [TerminalSession] {
        groups.flatMap(\.sessions).filter { scope.allows(workspaceID: $0.id) }
    }

    private func mutateLocalAPIPane(
        scope: LocalAPITargetScope,
        operation: LocalAPIOperation,
        request: LocalAPIRequest,
        didSplit: (UUID, UUID) -> Void,
        didClose: (UUID, TerminalSession?) -> Void
    ) throws -> LocalAPIPane {
        let resolved = try resolveLocalAPIPane(request, scope: scope)
        let workspace = resolved.workspace
        let target = resolved.target
        let workspaceID = target.workspaceID
        let paneID = target.paneID
        switch operation {
        case .split:
            guard let direction = request.direction, let edge = PaneMoveEdge(rawValue: direction) else {
                throw LocalAPIError.invalidRequest
            }
            // Creating a persistent shell on a remote host requires a direct user action.
            guard resolved.pane.executionPlan.remoteOwnedExecution == nil else { throw LocalAPIError.unsupportedTarget }
            try validateLocalAPIName(request.name, in: workspace)
            guard let newID = splitPane(on: edge, relativeTo: paneID, in: workspaceID, preserveFocus: true) else {
                throw LocalAPIError.staleTarget
            }
            didSplit(newID, paneID)
            return try nameLocalAPIPane(newID, workspaceID: workspaceID, name: request.name)
        case .focus:
            setActivePane(id: paneID, in: workspaceID)
            selectedSessionID = workspaceID
        case .close:
            guard let result = closePane(id: paneID, in: workspaceID) else { throw LocalAPIError.staleTarget }
            switch result {
            case .pane: didClose(paneID, nil)
            case .session: didClose(paneID, workspace)
            }
        default:
            throw LocalAPIError.unsupportedOperation
        }
        return target
    }

    private func validateLocalAPIName(_ name: String?, in workspace: TerminalSession? = nil) throws {
        guard let name else { return }
        let key = Self.localAPINameKey(name)
        guard !key.isEmpty else { throw LocalAPIError.invalidRequest }
        guard workspace?.panes.contains(where: { $0.isTitleUserEdited && Self.localAPINameKey($0.title) == key }) != true else {
            throw LocalAPIError.duplicateName
        }
    }

    // Names are routing keys: "Worker", "worker" and "Worker" plus an invisible mark must be one name.
    private static func localAPINameKey(_ name: String) -> String {
        UnicodeHygiene.sanitize(
            SessionStoreText.sanitizedTitle(name),
            maxLength: SessionStoreText.maxTitleLength,
            stripInvisibleRoutingScalars: true
        ).lowercased()
    }

    private func nameLocalAPIPane(_ paneID: UUID, workspaceID: UUID, name: String?) throws -> LocalAPIPane {
        if let name { renamePane(sessionID: workspaceID, paneID: paneID, title: name) }
        guard let pane = session(id: workspaceID)?.layout.pane(id: paneID) else { throw LocalAPIError.staleTarget }
        return try localAPIPane(pane, workspaceID: workspaceID)
    }

    func localAPIPane(_ pane: TerminalPane, workspaceID: UUID) throws -> LocalAPIPane {
        guard let target = localAPITargets[pane.id], target.workspaceID == workspaceID else {
            throw LocalAPIError.staleTarget
        }
        return LocalAPIPane(
            paneID: pane.id, workspaceID: workspaceID, name: pane.isTitleUserEdited ? pane.title : nil,
            targetVersion: target.version
        )
    }
}
