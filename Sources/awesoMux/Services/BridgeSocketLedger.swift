import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation

/// Tracks each session's last published generation and exact socket path.
/// Never sweep the shared `/tmp/awesomux-bridge-*` prefix by age or glob:
/// a sibling pane may still be using a matching socket. Rollback owns its
/// unpublished paths separately. A crash loses the ledger, so orphaned
/// files must not be cleaned up automatically.
///
/// Per-pane serialization doesn't protect this record across panes.
actor BridgeSocketLedger {
    struct Entry: Sendable, Equatable {
        let generation: Int
        let remoteSocketPath: String
        /// When this generation was published.
        let mintedAt: Date
    }

    private var entries: [TerminalSessionID: Entry] = [:]

    /// An empty ledger starts a fresh epoch at generation 1, including
    /// on the first attach after an app restart.
    func previousGeneration(for session: TerminalSessionID) -> Int {
        entries[session]?.generation ?? 0
    }

    /// Commit only after publication and return the old path for teardown.
    /// Advancing earlier would lose the live path on a failed publish.
    @discardableResult
    func commit(
        session: TerminalSessionID,
        generation: Int,
        remoteSocketPath: String,
        mintedAt: Date
    ) -> Entry? {
        let previous = entries[session]
        entries[session] = Entry(
            generation: generation,
            remoteSocketPath: remoteSocketPath,
            mintedAt: mintedAt
        )
        return previous
    }

    /// The exact remote socket path last minted for `session`, for the
    /// pane-close teardown path (a different caller than the preflight, which
    /// already gets the prior path back from `commit`). Removal by this exact
    /// value only — callers never derive a glob from it.
    func remoteSocketPath(for session: TerminalSessionID) -> String? {
        entries[session]?.remoteSocketPath
    }

    /// Drops a session's entry once its pane has fully closed and its socket
    /// has been removed by exact path. Idempotent.
    func forget(_ session: TerminalSessionID) {
        entries.removeValue(forKey: session)
    }

    /// Atomic compare-and-forget: drops the entry only if it still names
    /// `remoteSocketPath`. A teardown that captured a generation's own socket
    /// path uses this so a successor re-mint's entry — committed under the same
    /// session key while the teardown was suspended on its ssh awaits — is never
    /// mistakenly forgotten (which would reset the successor's
    /// `previousGeneration` to 0). The check and the removal must share one
    /// actor hop; a caller doing `remoteSocketPath(for:)` then `forget(_:)`
    /// reopens exactly the race this closes. Idempotent.
    func forget(_ session: TerminalSessionID, ifMatches remoteSocketPath: String) {
        guard entries[session]?.remoteSocketPath == remoteSocketPath else { return }
        entries.removeValue(forKey: session)
    }
}
