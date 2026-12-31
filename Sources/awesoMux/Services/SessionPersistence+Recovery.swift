import AwesoMuxConfig
import AwesoMuxCore
import Darwin
import Foundation
import SecureFileIO
import os

extension SessionPersistence {
    /// Re-runs `load`'s validation without adopting the store it restores, so a
    /// caller that wants to show the user what was found can have it. The live
    /// session is authoritative here, so only the warning survives.
    ///
    /// Returns `nil` — validating nothing — when the snapshot has already been
    /// validated, when a gate is already up, or when a replacement is in flight.
    /// Re-entering `load` in those states would clear that gate, strand the
    /// replacement on a warning ID that no longer matches, and write a duplicate
    /// archive whose prune could evict genuine older evidence.
    static func validateSnapshotForNewlyEnabledRestore() -> SessionRecoveryWarning? {
        guard activeRecoveryReplacementWarningID == nil else { return nil }
        // Already validated — by a save that beat the toggle to it, or by
        // launch. Re-entering `load` would clear a live gate and duplicate an
        // archive, so hand back what that validation found instead.
        guard !hasValidatedSnapshotOnDisk else {
            return blockedRecoveryWarningID == nil ? nil : lastRaisedRecoveryWarning
        }
        guard blockedRecoveryWarningID == nil else { return nil }
        // `load` reads and archives before it raises the gate, so a write
        // scheduled moments ago could still fire into that window. Cancelling
        // closes the schedulable half; the rest is the ceiling documented on
        // `blockedRecoveryWarningID`.
        cancelAutomaticWrites()
        return load(generatedDocumentPrune: { _ in }).recoveryWarning
    }

    /// The write chokepoint's half of the same protection. Launching with
    /// "Restore workspaces" off skips `load` entirely, so without this the first
    /// write of the session lands on a snapshot nothing has inspected —
    /// overwriting a corrupt one un-archived and un-gated.
    ///
    /// Checked here rather than only at the settings toggle because `save` is
    /// reached from a store-owned callback (`onDisplayOnlyTitleWrite`) and from
    /// an `onAppear` that runs whenever the primary window is reopened, neither
    /// of which is co-located with the view modifier observing the setting.
    /// Anchoring the guard to the trigger left those writers uncovered.
    static func validateSnapshotOnDiskIfNeeded() {
        // Same guard `validateSnapshotForNewlyEnabledRestore` carries, and for
        // the same reason: `load()` clears `blockedRecoveryWarningID` on its
        // first line and re-derives it, so re-entering it mid-replacement
        // installs a NEW warning ID. The outstanding write then completes
        // against an ID nothing matches — `flush`'s gate transfer is skipped and
        // the approved replacement is reported `.warningNotActive`.
        //
        // The guard belongs here rather than at either caller: `save` reaches
        // this from a store-owned callback, and the terminate flush reaches it
        // after `restoreWorkspacesDidTurnOff` re-armed the latch. Deferring is
        // safe — the latch stays false, so the next writer validates once the
        // replacement has resolved.
        guard activeRecoveryReplacementWarningID == nil else { return }
        guard !hasValidatedSnapshotOnDisk else { return }
        // Keep the warning available to the save completion and settings
        // toggle even though the restored store is discarded.
        lastRaisedRecoveryWarning = load(generatedDocumentPrune: { _ in }).recoveryWarning
    }

    /// Both halves of turning "Restore workspaces" off. `save` hands its
    /// captured snapshot to a detached task that cannot re-read the setting, so
    /// opting out leaves a write in flight that would clobber the very snapshot
    /// the opt-out exists to preserve.
    static func restoreWorkspacesDidTurnOff() {
        cancelAutomaticWrites()
        // Re-arm validation. Nothing watches the file while restore is off, so
        // it may be replaced or corrupted before the user opts back in; a
        // once-per-process latch would let that land un-archived.
        hasValidatedSnapshotOnDisk = false
    }

    static func canAcknowledgeRecoveryWarning(_ warning: SessionRecoveryWarning) -> Bool {
        guard blockedRecoveryWarningID == warning.id,
            activeRecoveryReplacementWarningID == nil
        else { return false }
        // Only ENOENT means the user removed the protected file. A dangling
        // symlink or an unreadable path must still require explicit replacement.
        var status = stat()
        if lstat(snapshotURL.path, &status) != 0 {
            return errno == ENOENT
        }
        guard warning.permitsWritesAfterAcknowledgement,
            let identity = warning.protectedSnapshotIdentity
        else { return false }
        return UInt64(status.st_dev) == identity.device
            && UInt64(status.st_ino) == identity.inode
    }

    /// - Parameter store: the state to persist once the gate is released, or
    ///   `nil` to only release it. Acknowledgement is reachable long after
    ///   launch through the recovery-review affordance, by which point the user
    ///   may have turned "Restore workspaces" off — forcing a write then would
    ///   ignore that opt-out.
    @discardableResult
    static func acknowledgeRecoveryWarning(
        _ warning: SessionRecoveryWarning,
        thenSaving store: SessionStore?,
        completion: (@MainActor @Sendable (Result<Void, RecoverySnapshotReplacementError>) -> Void)? = nil
    ) -> Bool {
        guard canAcknowledgeRecoveryWarning(warning) else { return false }
        blockedRecoveryWarningID = nil
        // Symmetric with `replaceSnapshotAfterRecovery`: releasing the gate is
        // not persistence. Without this the acknowledged state waits for some
        // unrelated mutation to happen to schedule a write.
        if let store {
            save(store, completion: completion)
        }
        return true
    }

    /// Replaces a protected snapshot after an explicit user choice. Encoding,
    /// hashing, and owner-only atomic I/O run on a utility task. The ordinary
    /// continuation releases the gate and schedules the latest state; a
    /// concurrent termination flush can instead transfer the gate and persist
    /// that latest state synchronously.
    static func replaceSnapshotAfterRecovery(
        with store: SessionStore,
        warning: SessionRecoveryWarning,
        afterSnapshotCapture: () -> Void = {},
        catchUpSaveCompletion: (
            @MainActor @Sendable (
                Result<Void, RecoverySnapshotReplacementError>
            ) -> Void
        )? = nil,
        snapshotWriter:
            @escaping @Sendable (SessionSnapshot) -> Result<
                Void, RecoverySnapshotReplacementError
            > = {
                writeSnapshot($0, forceWrite: true)
            },
        generatedDocumentPrune: (SessionStore) -> Void = {
            scheduleGeneratedDocumentPrune(keeping: $0)
        }
    ) async -> Result<Void, RecoverySnapshotReplacementError> {
        guard
            blockedRecoveryWarningID == warning.id,
            activeRecoveryReplacementWarningID == nil
        else {
            return .failure(.warningNotActive)
        }
        activeRecoveryReplacementWarningID = warning.id

        // Capture the store's COW snapshot on MainActor, then keep JSONEncoder,
        // hashing, and filesystem I/O off the UI thread. JSONEncoder exposes no
        // output-budget hook, so the post-encode byte cap bounds persisted data
        // but cannot prevent the encoder's temporary allocation itself.
        let snapshot = store.snapshot()
        let snapshotCapturedAt = Date()
        afterSnapshotCapture()
        recoveryWriteCoordinator.beginWrite(for: warning.id)
        let result = await Task.detached(priority: .utility) {
            let result = snapshotWriter(snapshot)
            recoveryWriteCoordinator.finishWrite(with: writeOutcome(for: result))
            return result
        }.value
        if !recoveryWriteCoordinator.timedOut(for: warning.id) {
            clearUnsavedIncidentAnchor(
                after: result,
                resolvedSnapshotCapturedAt: snapshotCapturedAt
            )
        }
        if let transferredOutcome = recoveryWriteCoordinator.transferredGateOutcome(
            for: warning.id
        ) {
            activeRecoveryReplacementWarningID = nil
            recoveryWriteCoordinator.endTransaction(for: warning.id)
            catchUpSaveCompletion?(writeResult(for: transferredOutcome))
            return .success(())
        }
        guard case .success = result else {
            activeRecoveryReplacementWarningID = nil
            recoveryWriteCoordinator.endTransaction(for: warning.id)
            return result
        }
        guard blockedRecoveryWarningID == warning.id else {
            activeRecoveryReplacementWarningID = nil
            recoveryWriteCoordinator.endTransaction(for: warning.id)
            return .failure(.warningNotActive)
        }
        blockedRecoveryWarningID = nil
        activeRecoveryReplacementWarningID = nil
        recoveryWriteCoordinator.endTransaction(for: warning.id)
        // The store can change while the utility write is in flight. Persist
        // that newer state through the ordinary coalescing path now that the
        // protected baseline has been replaced successfully.
        save(store, completion: catchUpSaveCompletion)
        generatedDocumentPrune(store)
        return .success(())
    }

    nonisolated static func writeOutcome(
        for result: Result<Void, RecoverySnapshotReplacementError>
    ) -> RecoverySnapshotWriteOutcome {
        switch result {
        case .success:
            return .success
        case .failure(.snapshotTooLarge):
            return .snapshotTooLarge
        case .failure(.warningNotActive), .failure(.writeFailed):
            return .writeFailed
        }
    }

    private static func writeResult(
        for outcome: RecoverySnapshotWriteOutcome
    ) -> Result<Void, RecoverySnapshotReplacementError> {
        switch outcome {
        case .success:
            return .success(())
        case .snapshotTooLarge:
            return .failure(.snapshotTooLarge)
        case .writeFailed:
            return .failure(.writeFailed)
        }
    }

    nonisolated static func writeSnapshot(
        _ snapshot: SessionSnapshot,
        forceWrite: Bool = false,
        isCancelled: () -> Bool = { false },
        capturingEncodedSnapshot: (Data) -> Void = { _ in }
    ) -> Result<Void, RecoverySnapshotReplacementError> {
        do {
            try FileManager.default.createOwnerOnlyDirectory(at: supportDirectoryURL)
            try FileManager.default.setOwnerOnlyPermissions(onDirectoryAt: supportDirectoryURL)

            let data = try encodeSnapshot(snapshot)
            // Handed to `flush`'s archive fallback so the failure path doesn't
            // encode the same snapshot a second time.
            capturingEncodedSnapshot(data)
            guard data.count <= maxSnapshotBytes else {
                logger.error(
                    "refusing to save session snapshot because encoded state exceeds maximum supported size: \(data.count, privacy: .public) bytes"
                )
                return .failure(.snapshotTooLarge)
            }
            let digest = StableDataDigest(data: data)

            // Single critical section across check → write → record so two
            // concurrent saves of the same payload can't both pass the gate
            // and double-write. The fileExists check is what fixes the
            // silent durability bug: if `session-state.json` was externally
            // deleted while the app was running, the in-memory digest would
            // otherwise still match and the terminate-time flush would
            // leave no restore file at all.
            lastWrittenDigestLock.lock()
            defer { lastWrittenDigestLock.unlock() }
            // Re-check cancellation inside the lock, not just before the sleep:
            // `flush()`'s `task.cancel()` happens-before its own synchronous
            // `writeSnapshot`, so whichever holder wins this lock, the debounced
            // task either writes first (then flush overwrites) or sees cancelled
            // and skips — it can never clobber flush's newer snapshot with stale
            // bytes. `flush()` passes the default `{ false }`, so its write is
            // never suppressed by ambient cancellation of the terminate context.
            guard !isCancelled() else { return .success(()) }
            let snapshotPath = snapshotURL.path
            let snapshotIsUsable =
                FileManager.default.fileExists(atPath: snapshotPath)
                && FileManager.default.isReadableFile(atPath: snapshotPath)
            if !forceWrite,
                !digestWriteGate.shouldWrite(digest, snapshotFileExists: snapshotIsUsable)
            {
                return .success(())
            }

            if snapshot.schemaVersion >= 8 {
                try backUpLegacySnapshotBeforeUpgrade(replacingAfterRecovery: forceWrite)
            }
            try FileManager.default.writeOwnerOnlyFile(
                at: snapshotURL,
                contents: data
            )
            digestWriteGate.recordWritten(digest)
            return .success(())
        } catch {
            logger.error("failed to save session snapshot: \(error.localizedDescription, privacy: .public)")
            return .failure(.writeFailed)
        }
    }

    nonisolated private static func backUpLegacySnapshotBeforeUpgrade(replacingAfterRecovery: Bool) throws {
        var status = stat()
        if lstat(snapshotURL.path, &status) != 0 {
            let error = POSIXErrorCode(rawValue: errno) ?? .EIO
            if error == .ENOENT { return }
            throw POSIXError(error)
        }

        let handle: SecureFileReadHandle
        let original: Data
        do {
            handle = try SecureFileReader.open(at: snapshotURL, symlinkPolicy: .rejectFinalComponent)
            original = try handle.read(maximumBytes: maxSnapshotBytes)
            guard maxJSONNestingDepth(in: original) <= maxSnapshotNestingDepth else {
                throw SecureFileReadError.unreadable
            }
        } catch  where replacingAfterRecovery {
            // The user approved replacing this unusable file, so having nothing
            // to back up must not block the recovery.
            return
        }
        guard let version = try? SessionSnapshot.decodingSchemaVersion(from: original),
            version < 8, (try? SessionSnapshot.decode(from: original)) != nil
        else { return }

        let archiveURL = supportDirectoryURL.appending(
            path: "session-state.pre-v8-\(archiveTimestamp())-\(UUID().uuidString.prefix(8)).json"
        )
        guard !FileManager.default.fileExists(atPath: archiveURL.path),
            snapshotPathMatches(handle.identity)
        else { throw POSIXError(.EEXIST) }
        try FileManager.default.writeOwnerOnlyFile(at: archiveURL, contents: original)
        guard snapshotPathMatches(handle.identity) else { throw POSIXError(.EBUSY) }
        pruneQuarantineArchives(prefix: "session-state.pre-v8-", preservingFileName: archiveURL.lastPathComponent)
    }
}
