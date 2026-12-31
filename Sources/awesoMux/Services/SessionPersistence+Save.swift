import AwesoMuxConfig
import AwesoMuxCore
import Darwin
import Foundation
import SecureFileIO
import os

extension SessionPersistence {
    /// Coalesces requests into fixed windows. Structural changes promote a
    /// pending title-only checkpoint to a 500 ms window. Later title requests
    /// refresh the payload and leave a structural deadline in place.
    static func save(
        _ store: SessionStore,
        reason: SaveReason = .structural,
        completion: (@MainActor @Sendable (Result<Void, RecoverySnapshotReplacementError>) -> Void)? = nil
    ) {
        validateSnapshotOnDiskIfNeeded()
        guard blockedRecoveryWarningID == nil else {
            completion?(.failure(.warningNotActive))
            return
        }
        latestCheckpoint = Checkpoint(snapshot: store.snapshot(), capturedAt: Date(), completion: completion)
        if let scheduledCheckpoint {
            guard scheduledCheckpoint.reason == .displayOnlyTitle, reason == .structural else { return }
            scheduledCheckpoint.task.cancel()
        }
        let environment = readEnvironment()
        let interval = reason == .structural ? debounceInterval : displayOnlyTitleCheckpointInterval
        let task = Task<Void, Never> { @MainActor in
            guard !Task.isCancelled else { return }
            try? await environment.sleep(interval)
            guard !Task.isCancelled else { return }
            scheduledCheckpoint = nil
            guard let checkpoint = latestCheckpoint else { return }
            latestCheckpoint = nil
            // Cancel only when dispatching a newer checkpoint, never on each
            // incoming change. The write lock's cancellation check orders these
            // writes exactly as it orders automatic writes against quit flush.
            pendingWrite?.cancel()
            pendingWrite = Task.detached(priority: .utility) {
                await environment.beforeAutomaticWrite()
                guard !Task.isCancelled else { return }
                let result = writeSnapshot(checkpoint.snapshot, isCancelled: { Task.isCancelled })
                guard !Task.isCancelled else { return }
                clearUnsavedIncidentAnchor(after: result, resolvedSnapshotCapturedAt: checkpoint.capturedAt)
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    checkpoint.completion?(result)
                }
            }
        }
        scheduledCheckpoint = (reason, task)
    }

    /// Cancels any pending debounced write before doing a synchronous final
    /// write. If an explicit recovery replacement is outstanding, wait for its
    /// captured snapshot, transfer the recovery gate after success, then write
    /// the latest quit-time state. Call from `applicationWillTerminate`.
    ///
    /// A gate refusal or ordinary write failure parks the quit-time state in a
    /// `session-state.unsaved-` archive first. A recovery-write timeout does not:
    /// starting another synchronous write in the same slow directory would make
    /// the timeout meaningless. The result still reports why the live file was
    /// not replaced, so the caller must handle it (hence no
    /// `@discardableResult`; it went missing at `applicationWillTerminate` for
    /// exactly that reason).
    static func flush(
        _ store: SessionStore,
        whileWaitingForRecoveryWrite: () -> Void = {},
        recoveryWriteWaitTimeout: TimeInterval = recoveryTerminationWaitTimeout
    ) -> Result<Void, RecoverySnapshotReplacementError> {
        // ONE capture for the whole terminate path. `SessionStore.snapshot()`
        // filters `recentlyClosed` against a fresh `Date()`, so two calls
        // straddling the 24h TTL boundary disagree — and the archive would then
        // test one snapshot's emptiness while writing the other's bytes,
        // dropping exactly the state this net exists to keep. Nothing can mutate
        // the store in between regardless: the wait below blocks the main
        // thread rather than yielding a MainActor turn.
        let snapshot = store.snapshot()
        let snapshotCapturedAt = Date()
        // Reuse whatever `writeSnapshot` already encoded. Both destinations take
        // the same bytes, and this runs synchronously on the MainActor inside
        // `applicationWillTerminate`, under a system kill deadline — a second
        // full `JSONEncoder` pass there buys nothing. Stays nil on the branches
        // that never reached an encode (gate up, or a failure carrying the
        // replacement's payload), where the archive encodes for the first time.
        var encodedSnapshot: Data?
        let result = writeLiveSnapshotForTermination(
            snapshot,
            snapshotCapturedAt: snapshotCapturedAt,
            whileWaitingForRecoveryWrite: whileWaitingForRecoveryWrite,
            recoveryWriteWaitTimeout: recoveryWriteWaitTimeout,
            capturingEncodedSnapshot: { encodedSnapshot = $0 }
        )
        // One call site, so no return path can be added that forgets it. The
        // recovery gate is the reachable cause, but a plain write failure loses
        // the same quit-time delta and deserves the same net.
        if case .failure = result, !recoveryWriteCoordinator.hasTimedOutWrite {
            archiveUnsavedSnapshot(snapshot, encodedSnapshot: encodedSnapshot)
        }
        return result
    }

    /// True while an explicit, user-approved recovery replacement has not yet
    /// resolved, so the terminate path knows to call `flush` even when
    /// automatic persistence is off. `flush` triggers the drain rather than
    /// performing it: the gate transfer only lands when
    /// `replaceSnapshotAfterRecovery`'s continuation resumes, which process
    /// exit may preempt — harmless, because the durable write already
    /// happened by then.
    ///
    /// Ceiling: this goes true inside `replaceSnapshotAfterRecovery`, one
    /// MainActor turn after the user approves the replacement, so a system
    /// quit landing in that gap still abandons it — the pre-#334 behaviour,
    /// which fails safe. Move the marker to the approval site if that gap ever
    /// shows up in a report.
    static var hasOutstandingRecoveryReplacement: Bool {
        activeRecoveryReplacementWarningID != nil
    }

    private static func writeLiveSnapshotForTermination(
        _ snapshot: SessionSnapshot,
        snapshotCapturedAt: Date,
        whileWaitingForRecoveryWrite: () -> Void,
        recoveryWriteWaitTimeout: TimeInterval,
        capturingEncodedSnapshot: (Data) -> Void = { _ in }
    ) -> Result<Void, RecoverySnapshotReplacementError> {
        validateSnapshotOnDiskIfNeeded()
        cancelAutomaticWrites()
        if recoveryWriteCoordinator.hasActiveWrite {
            whileWaitingForRecoveryWrite()
        }
        let waitResult = recoveryWriteCoordinator.waitForCompletion(timeout: recoveryWriteWaitTimeout)
        switch waitResult {
        case let .completed(warningID, outcome) where blockedRecoveryWarningID == warningID:
            switch outcome {
            case .success:
                blockedRecoveryWarningID = nil
                let latestResult = writeSnapshot(
                    snapshot,
                    capturingEncodedSnapshot: capturingEncodedSnapshot
                )
                clearUnsavedIncidentAnchor(
                    after: latestResult,
                    resolvedSnapshotCapturedAt: snapshotCapturedAt
                )
                recoveryWriteCoordinator.transferGate(
                    for: warningID,
                    latestWriteOutcome: writeOutcome(for: latestResult)
                )
                return latestResult
            case .snapshotTooLarge:
                return .failure(.snapshotTooLarge)
            case .writeFailed:
                return .failure(.writeFailed)
            }
        case .timedOut:
            logger.error(
                "timed out waiting for recovery replacement during termination; skipping a second write to the same directory"
            )
            return .failure(.writeFailed)
        case .completed, .idle:
            break
        }
        guard blockedRecoveryWarningID == nil else {
            return .failure(.warningNotActive)
        }
        let result = writeSnapshot(
            snapshot,
            capturingEncodedSnapshot: capturingEncodedSnapshot
        )
        clearUnsavedIncidentAnchor(
            after: result,
            resolvedSnapshotCapturedAt: snapshotCapturedAt
        )
        return result
    }

    /// Best-effort quit-time copy of state that could not reach
    /// `session-state.json`. Deliberately does NOT go through `writeSnapshot`:
    /// that records the written digest, and a sidecar teaching the digest gate
    /// that the live file already holds these bytes would suppress the next
    /// real write. Joins the recovery-archive family — same directory, same
    /// owner-only mode, same ten-file retention cap.
    ///
    /// A later successful quit adds no archive, so the newest one can be older
    /// than `session-state.json`: compare timestamps before recovering one by
    /// hand, and copy it rather than rename it.
    ///
    /// Ceiling: when `.snapshotTooLarge` came from this store the same cap
    /// blocks the archive too, and on `.writeFailed` it is often targeting the
    /// filesystem that just refused a write. Not always, though — on the
    /// coordinator branches the failure carries the *replacement's* payload, so
    /// this store may archive fine. Every outcome logs. The gate path is the one
    /// it rescues reliably.
    nonisolated private static func archiveUnsavedSnapshot(
        _ snapshot: SessionSnapshot,
        encodedSnapshot: Data? = nil
    ) {
        // A blocked load hands back an empty `SessionStore`, and a quit on that
        // store has nothing worth keeping. Archiving it anyway would spend one
        // of ten retained slots and, on repeated stuck launches, evict the one
        // archive holding the pre-incident session.
        guard !snapshot.groups.isEmpty || !snapshot.recentlyClosed.isEmpty else { return }
        let archiveURL = supportDirectoryURL.appending(
            path: "session-state.unsaved-\(archiveTimestamp())-\(UUID().uuidString.prefix(8)).json"
        )
        guard !FileManager.default.fileExists(atPath: archiveURL.path) else {
            logger.error("refusing to archive unsaved session state because destination exists")
            return
        }
        do {
            let data = try encodedSnapshot ?? encodeSnapshot(snapshot)
            guard data.count <= maxSnapshotBytes else {
                logger.error(
                    "refusing to archive unsaved session state because it exceeds maximum supported size: \(data.count, privacy: .public) bytes"
                )
                return
            }
            try FileManager.default.createOwnerOnlyDirectory(at: supportDirectoryURL)
            try FileManager.default.setOwnerOnlyPermissions(onDirectoryAt: supportDirectoryURL)
            try FileManager.default.writeOwnerOnlyFile(at: archiveURL, contents: data)
            logger.error(
                "archived unsaved session state to \(archiveURL.lastPathComponent, privacy: .public)"
            )
            let incidentAnchorFileName = ensureUnsavedIncidentAnchor(for: archiveURL)
            pruneQuarantineArchives(
                prefix: "session-state.unsaved-",
                preservingFileName: incidentAnchorFileName
            )
        } catch {
            logger.error(
                "failed to archive unsaved session state: \(error.localizedDescription, privacy: .public)"
            )
        }
    }
}
