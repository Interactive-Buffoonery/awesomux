import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import Observation

extension SessionManagerModel {
    func activate(_ row: DaemonRow) async -> ActivationResult {
        guard let live = await AmxBackend.listSessionsResult() else {
            return .inventoryUnavailable
        }
        guard let daemon = live.first(where: { $0.id == row.id }) else {
            await refresh()
            return .unavailable
        }
        guard daemon.pid == row.pid, daemon.createdEpoch == row.createdEpoch else {
            await refresh()
            return .changed
        }
        if row.daemonPID != daemon.daemonPID {
            await refresh()
            return .changed
        }
        if let target = jumpTarget(for: row.id) {
            return .opened(sessionID: target.sessionID, paneID: target.paneID)
        }
        guard daemon.recoveryMetadata?.isRemoteCarrier != true else { return .unavailable }
        guard daemon.clients == 0 else {
            await refresh()
            return .changed
        }

        return await recover(row, daemon: daemon, live: live)
    }

    private func recover(_ row: DaemonRow, daemon: LiveDaemon, live: [LiveDaemon]) async -> ActivationResult {
        let provisional: DaemonRecoveryHandle
        let kind: ActivationResultKind
        let confirmationTargets: [LiveDaemon]
        if let entry = store.recentlyClosedWorkspace(containing: row.id) {
            guard let restorableDaemons = restorableDaemons(for: entry, in: live) else {
                await refresh()
                return .changed
            }
            for target in restorableDaemons {
                SessionRecoveryConfirmationCenter.shared.begin(
                    target.id, daemonPID: target.daemonPID, createdEpoch: target.createdEpoch
                )
            }
            guard let restored = store.provisionallyRestore(entry, daemonID: row.id) else {
                for target in restorableDaemons {
                    SessionRecoveryConfirmationCenter.shared.cancel(target.id)
                }
                return .unavailable
            }
            provisional = restored
            kind = .restored
            confirmationTargets = restorableDaemons
        } else {
            SessionRecoveryConfirmationCenter.shared.begin(
                daemon.id, daemonPID: daemon.daemonPID, createdEpoch: daemon.createdEpoch
            )
            guard
                let recovered = store.recoverDaemon(
                    id: row.id,
                    metadata: daemon.recoveryMetadata
                        ?? DaemonRecoveryMetadata(
                            workspaceTitle: nil, paneTitle: nil, groupID: nil, groupName: nil,
                            groupRemote: nil, agentKind: nil),
                    cwd: daemon.cwd
                )
            else {
                SessionRecoveryConfirmationCenter.shared.cancel(daemon.id)
                return .unavailable
            }
            provisional = recovered
            kind = .recovered
            confirmationTargets = [daemon]
        }
        return await finishRecovery(provisional, for: row, kind: kind, confirmationTargets: confirmationTargets)
    }

    private func finishRecovery(
        _ provisional: DaemonRecoveryHandle, for row: DaemonRow,
        kind: ActivationResultKind, confirmationTargets: [LiveDaemon]
    ) async -> ActivationResult {
        let confirmed = await Self.waitForConfirmations(for: confirmationTargets.map(\.id))
        guard confirmed, !Task.isCancelled else {
            for target in confirmationTargets {
                SessionRecoveryConfirmationCenter.shared.cancel(target.id)
            }
            store.rollbackDaemonRecovery(provisional)
            await refresh()
            return Task.isCancelled ? .unavailable : .inventoryUnavailable
        }
        guard store.completeDaemonRecovery(provisional) else {
            await refresh()
            return .unavailable
        }
        store.drainRecentlyClosed(containing: row.id)
        await refresh()
        switch kind {
        case .restored:
            return .restored(sessionID: provisional.sessionID, paneID: provisional.paneID)
        case .recovered:
            return .recovered(sessionID: provisional.sessionID, paneID: provisional.paneID)
        }
    }

    private enum ActivationResultKind { case restored, recovered }

    static func waitForConfirmations(
        for ids: [TerminalSessionID],
        center: SessionRecoveryConfirmationCenter = .shared
    ) async -> Bool {
        await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            for id in ids {
                group.addTask { await center.wait(for: id) }
            }
            for await result in group where !result {
                group.cancelAll()
                return false
            }
            return true
        }
    }

    private func restorableDaemons(
        for entry: RecentlyClosedWorkspace,
        in live: [LiveDaemon]
    ) -> [LiveDaemon]? {
        var ids: Set<TerminalSessionID> = []
        entry.layout.forEachPane { ids.insert($0.terminalSessionID) }
        return Self.restorableDaemons(for: ids, in: live)
    }

    static func restorableDaemons(
        for ids: Set<TerminalSessionID>,
        in live: [LiveDaemon]
    ) -> [LiveDaemon]? {
        let byID = Dictionary(uniqueKeysWithValues: live.map { ($0.id, $0) })
        let daemons = ids.compactMap { byID[$0] }
        guard daemons.count == ids.count, daemons.allSatisfy({ $0.clients == 0 }) else {
            return nil
        }
        return daemons
    }

    // MARK: - Jump target

    struct JumpTarget {
        let groupID: UUID
        let sessionID: TerminalSession.ID
        let paneID: TerminalPane.ID
    }

    func jumpTarget(for id: TerminalSessionID) -> JumpTarget? {
        for group in store.groups {
            for session in group.sessions {
                if let pane = session.panes.first(where: { $0.terminalSessionID == id }) {
                    return JumpTarget(groupID: group.id, sessionID: session.id, paneID: pane.id)
                }
            }
        }
        return nil
    }
}
