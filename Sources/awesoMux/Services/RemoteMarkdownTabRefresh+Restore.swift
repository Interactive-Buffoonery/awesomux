import AwesoMuxCore
import SwiftUI

extension RemoteMarkdownTabRefresh {

    /// Bound SSH fan-out across hosts. Within a cache directory,
    /// `RemoteMarkdownFetchCoordinator` serializes fetches by SSH destination.
    private static let maxConcurrentRestoreRefreshes = 4

    /// Mark restored snapshots as saved copies before starting any opted-in
    /// refresh. Fetches update eligible tabs without changing selection.
    @MainActor
    static func scheduleRestoreRefresh(
        for store: SessionStore,
        automaticallyRefresh: Bool,
        coordinator: RemoteMarkdownRefreshCoordinator? = nil,
        snapshotFetcher: RemoteMarkdownSnapshotFetcher = .init(),
        fetch: (@MainActor (RemoteMarkdownReference) async -> RemoteMarkdownFetchOutcome?)? = nil
    ) {
        let targets = restoreTargets(in: store)
        guard !targets.isEmpty else { return }
        for target in targets {
            guard let tab = store.session(id: target.sessionID)?.layout.firstDocumentGroup?.tab(id: target.documentID),
                !RemoteMarkdownSnapshotFetcher.isFailureDocumentPath(tab.fileURL)
            else { continue }
            // Seed before yielding so a later actual fetch outcome always wins.
            RemoteSnapshotStalePolicy.note(.remoteNotRefreshed, path: tab.fileURL.standardizedFileURL.path)
        }
        guard automaticallyRefresh else { return }
        let candidates: [(RestoreTarget, URL)] = targets.compactMap { target in
            guard let tab = store.session(id: target.sessionID)?.layout.firstDocumentGroup?.tab(id: target.documentID),
                tab.remoteReadPolicy == .declaredIdentity
            else {
                return nil
            }
            return (target, tab.fileURL)
        }
        Task { @MainActor in
            let freshness = await Task.detached(priority: .utility) {
                candidates.map { target, url in
                    snapshotFetcher.isFreshSnapshot(at: url, for: target.identity)
                }
            }.value
            guard !Task.isCancelled else { return }
            var targets: [RestoreTarget] = []
            for ((target, url), isFresh) in zip(candidates, freshness) {
                guard let tab = store.session(id: target.sessionID)?.layout.firstDocumentGroup?.tab(id: target.documentID),
                    tab.remoteResourceIdentity == target.identity
                else { continue }
                if !isFresh || tab.fileURL != url {
                    targets.append(target)
                }
            }
            targets = interleavedRestoreTargets(targets)
            await refreshTargets(targets, in: store, coordinator: coordinator, fetch: fetch)
        }
    }

    @MainActor
    private static func refreshTargets(
        _ targets: [RestoreTarget], in store: SessionStore, coordinator: RemoteMarkdownRefreshCoordinator?,
        fetch: (@MainActor (RemoteMarkdownReference) async -> RemoteMarkdownFetchOutcome?)?
    ) async {
        // Bounded drain: awaiting the oldest running refresh before
        // starting past the limit keeps at most `maxConcurrentRestoreRefreshes`
        // in flight without a task group (whose Sendable closure could not
        // capture the session store).
        var running: [Task<RemoteMarkdownFetchOutcome?, Never>] = []
        var index = targets.startIndex
        while index != targets.endIndex, !Task.isCancelled {
            if running.count >= maxConcurrentRestoreRefreshes {
                _ = await running.removeFirst().value
            }
            let target = targets[index]
            targets.formIndex(after: &index)
            running.append(
                Task { @MainActor in
                    await refresh(
                        identity: target.identity,
                        documentID: target.documentID,
                        in: target.sessionID,
                        associatedWith: target.associatedTerminalPaneID,
                        sessionStore: store,
                        selectingTab: false,
                        announceOutcome: false,
                        // Speak a failure only for the tab the user is
                        // looking at; background tabs stay silent and a
                        // launch-time success is never narrated.
                        announceFailure: isSelectedRestoreTarget(target, in: store),
                        coordinator: coordinator,
                        fetch: fetch
                    )
                }
            )
        }
        for task in running {
            _ = await task.value
        }
    }

    /// Spread admission across SSH destinations, keeping first-seen host order
    /// and the original tab order within each host. Match the fetch coordinator's
    /// serialization key so one host's queued tabs do not occupy every slot.
    static func interleavedRestoreTargets(_ targets: [RestoreTarget]) -> [RestoreTarget] {
        var hostIndices: [String: Int] = [:]
        var buckets: [[RestoreTarget]] = []
        for target in targets {
            let host = target.identity.remoteTarget?.sshDestination ?? "local"
            if let index = hostIndices[host] {
                buckets[index].append(target)
            } else {
                hostIndices[host] = buckets.count
                buckets.append([target])
            }
        }
        var result: [RestoreTarget] = []
        result.reserveCapacity(targets.count)
        var active = Array(buckets.indices)
        var offset = 0
        while !active.isEmpty {
            for index in active {
                result.append(buckets[index][offset])
            }
            offset += 1
            active.removeAll { buckets[$0].count == offset }
        }
        return result
    }

    /// Pure enumeration of restore work — tests assert the walk without
    /// scheduling Tasks.
    @MainActor
    static func restoreTargets(in store: SessionStore) -> [RestoreTarget] {
        var targets: [RestoreTarget] = []
        for group in store.groups {
            for session in group.sessions {
                guard let documentGroup = session.layout.firstDocumentGroup else {
                    continue
                }
                for tab in documentGroup.tabs {
                    guard let identity = tab.remoteResourceIdentity,
                        identity.isSupportedRemoteMarkdownSnapshot
                    else {
                        continue
                    }
                    targets.append(
                        RestoreTarget(
                            sessionID: session.id,
                            documentID: tab.id,
                            identity: identity,
                            associatedTerminalPaneID: tab.associatedTerminalPaneID
                        )
                    )
                }
            }
        }
        return targets
    }

    /// Whether `target` is the document tab the user is currently looking at.
    /// Restore uses it to decide which failure may speak: narrating every tab at
    /// launch would be noise, but a failure over the visible document is a
    /// status change the reader must hear.
    @MainActor
    static func isSelectedRestoreTarget(
        _ target: RestoreTarget,
        in store: SessionStore
    ) -> Bool {
        store.selectedSessionID == target.sessionID
            && store.session(id: target.sessionID)?.layout.firstDocumentGroup?.selectedTabID
                == target.documentID
    }
}
