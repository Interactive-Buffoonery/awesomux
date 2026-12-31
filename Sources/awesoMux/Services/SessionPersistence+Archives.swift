import AwesoMuxConfig
import AwesoMuxCore
import Darwin
import Foundation
import SecureFileIO
import os

extension SessionPersistence {
    static func failedLoad(
        archiveResult: (url: URL?, error: String?),
        protectedSnapshotIdentity: SecureFileIdentity?
    ) -> LoadResult {
        let warning = SessionRecoveryWarning(
            kind: .archivedSnapshot(
                archivedSnapshotURL: archiveResult.url,
                archiveError: archiveResult.error
            ),
            protectedSnapshotIdentity: protectedSnapshotIdentity
        )
        lastRaisedRecoveryWarning = warning
        blockedRecoveryWarningID = warning.id
        return LoadResult(
            store: SessionStore(),
            recoveryWarning: warning
        )
    }

    static func conflictedLoad(
        store: SessionStore,
        openedData: Data,
        protectedSnapshotIdentity: SecureFileIdentity?
    ) -> LoadResult {
        let archiveResult = archiveConflictedSnapshot(openedData)
        return conflictedLoad(
            store: store,
            archiveResult: archiveResult,
            protectedSnapshotIdentity: protectedSnapshotIdentity
        )
    }

    static func conflictedLoad(
        store: SessionStore,
        archiveResult: (url: URL?, error: String?),
        protectedSnapshotIdentity: SecureFileIdentity?
    ) -> LoadResult {
        let warning = SessionRecoveryWarning(
            kind: .snapshotConflict(
                archivedSnapshotURL: archiveResult.url,
                archiveError: archiveResult.error
            ),
            protectedSnapshotIdentity: protectedSnapshotIdentity
        )
        lastRaisedRecoveryWarning = warning
        blockedRecoveryWarningID = warning.id
        return LoadResult(store: store, recoveryWarning: warning)
    }

    nonisolated static func archiveCorruptedSnapshot(
        _ originalData: Data,
        expectedIdentity: SecureFileIdentity?,
        afterValidation: () throws -> Void
    ) -> (url: URL?, error: String?) {
        let archiveURL = supportDirectoryURL.appending(
            path: "session-state.corrupted-\(archiveTimestamp())-\(UUID().uuidString.prefix(8)).json"
        )

        guard !FileManager.default.fileExists(atPath: archiveURL.path) else {
            let message = "refusing to archive session snapshot because destination exists"
            logger.error("\(message, privacy: .public)")
            return (nil, message)
        }

        do {
            try FileManager.default.createOwnerOnlyDirectory(at: supportDirectoryURL)
            try FileManager.default.setOwnerOnlyPermissions(onDirectoryAt: supportDirectoryURL)
            try FileManager.default.writeOwnerOnlyFile(
                at: archiveURL,
                contents: originalData
            )

            guard let expectedIdentity, snapshotPathMatches(expectedIdentity) else {
                let message = "session snapshot path changed after opening; archived read bytes and left replacement untouched"
                logger.error("\(message, privacy: .public)")
                pruneQuarantineArchives(prefix: "session-state.corrupted-")
                return (archiveURL, message)
            }

            try afterValidation()
            guard snapshotPathMatches(expectedIdentity) else {
                let message = "session snapshot path changed after validation; archived read bytes and left replacement untouched"
                logger.error("\(message, privacy: .public)")
                pruneQuarantineArchives(prefix: "session-state.corrupted-")
                return (archiveURL, message)
            }

            // Keep the live path in place. POSIX has no conditional unlink that
            // removes a directory entry only if it still names this descriptor;
            // a path-based remove after validation can delete a replacement.
            // The exact opened bytes are archived above, and the recovery
            // warning blocks the initial save until the user acknowledges it.
            // Filename only, `.public`, across all four families: it carries the
            // family, timestamp and id a bug report needs, while the enclosing
            // support directory sits under the user's home and would put their
            // account short name into any sysdiagnose or log export. The alert
            // still shows the full path to the user who owns it.
            logger.error(
                "archived unreadable session snapshot to \(archiveURL.lastPathComponent, privacy: .public)"
            )
            pruneQuarantineArchives(prefix: "session-state.corrupted-")
            return (archiveURL, nil)
        } catch {
            let message = error.localizedDescription
            logger.error("failed to archive unreadable session snapshot: \(message, privacy: .public)")
            return (nil, message)
        }
    }

    nonisolated static func archiveSanitizedOriginalSnapshot(
        _ originalData: Data,
        expectedIdentity: SecureFileIdentity?
    ) -> (url: URL?, error: String?) {
        guard let expectedIdentity, snapshotPathMatches(expectedIdentity) else {
            let message = "session snapshot path changed after opening; left replacement untouched"
            logger.error("\(message, privacy: .public)")
            return (nil, message)
        }

        let archiveURL = supportDirectoryURL.appending(
            path: "session-state.sanitized-\(archiveTimestamp())-\(UUID().uuidString.prefix(8)).json"
        )

        guard !FileManager.default.fileExists(atPath: archiveURL.path) else {
            let message = "refusing to archive session snapshot because destination exists"
            logger.error("\(message, privacy: .public)")
            return (nil, message)
        }

        do {
            try FileManager.default.createOwnerOnlyDirectory(at: supportDirectoryURL)
            try FileManager.default.setOwnerOnlyPermissions(onDirectoryAt: supportDirectoryURL)
            // Write the exact bytes we already decoded rather than re-reading
            // the file by path: a path copy can race a concurrent swap (TOCTOU)
            // and preserve the wrong snapshot, and `copyItem` would follow a
            // symlink at the source. Writing `originalData` guarantees the
            // archive matches the snapshot that produced this sanitized restore.
            try FileManager.default.writeOwnerOnlyFile(
                at: archiveURL,
                contents: originalData
            )
            guard snapshotPathMatches(expectedIdentity) else {
                let message = "session snapshot path changed while archiving; archived read bytes and left replacement untouched"
                logger.error("\(message, privacy: .public)")
                pruneQuarantineArchives(prefix: "session-state.sanitized-")
                return (archiveURL, message)
            }
            logger.error(
                "archived sanitized session snapshot to \(archiveURL.lastPathComponent, privacy: .public)"
            )
            pruneQuarantineArchives(prefix: "session-state.sanitized-")
            return (archiveURL, nil)
        } catch {
            let message = error.localizedDescription
            logger.error("failed to archive sanitized session snapshot: \(message, privacy: .public)")
            return (nil, message)
        }
    }

    nonisolated private static func archiveConflictedSnapshot(
        _ openedData: Data
    ) -> (url: URL?, error: String?) {
        let archiveURL = supportDirectoryURL.appending(
            path: "session-state.conflict-\(archiveTimestamp())-\(UUID().uuidString.prefix(8)).json"
        )

        do {
            try FileManager.default.createOwnerOnlyDirectory(at: supportDirectoryURL)
            try FileManager.default.setOwnerOnlyPermissions(onDirectoryAt: supportDirectoryURL)
            try FileManager.default.writeOwnerOnlyFile(
                at: archiveURL,
                contents: openedData
            )
            logger.error(
                "archived conflicted session snapshot to \(archiveURL.lastPathComponent, privacy: .public)"
            )
            pruneQuarantineArchives(prefix: "session-state.conflict-")
            return (archiveURL, nil)
        } catch {
            let message = error.localizedDescription
            logger.error("failed to archive conflicted session snapshot: \(message, privacy: .public)")
            return (nil, message)
        }
    }

    nonisolated static var snapshotPathExists: Bool {
        var status = stat()
        return lstat(snapshotURL.path, &status) == 0
    }

    nonisolated static func snapshotPathMatches(
        _ expectedIdentity: SecureFileIdentity
    ) -> Bool {
        var status = stat()
        guard lstat(snapshotURL.path, &status) == 0 else {
            return false
        }
        return UInt64(status.st_dev) == expectedIdentity.device
            && UInt64(status.st_ino) == expectedIdentity.inode
    }

    nonisolated static func archiveTimestamp() -> String {
        archiveDateFormatter.string(from: Date())
    }

    /// Keep only `maxQuarantineArchives` `session-state.<kind>-` files so
    /// repeated truncations (power loss, disk full) can't accumulate quarantine
    /// files indefinitely. Best-effort: sort by creation date and trash the
    /// excess.
    ///
    /// Anyone changing the cap should change it knowing which end matters. The
    /// three load-time families re-archive the *same* bad snapshot on every
    /// relaunch into it, so their oldest copy is the most redundant and plain
    /// oldest-first eviction is right. `session-state.unsaved-` inverts that:
    /// each file is a different session captured at a different quit, and the
    /// earliest is the one taken closest to the incident — the last good state
    /// before things went wrong. The first archive in an incident anchors an
    /// owner-only incident marker — seeded from the earliest surviving capture
    /// when the incident predates the marker mechanism (#339) — and a live save
    /// resolves it only if its snapshot was captured after the marker was
    /// written. Resolution rewrites the marker as a resolved boundary, so a
    /// later incident pins its own first capture without deleting retained
    /// evidence from earlier incidents merely because saving resumed.
    nonisolated static let maxQuarantineArchives = 10

    nonisolated static func pruneQuarantineArchives(
        prefix: String,
        preservingFileName: String? = nil
    ) {
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: supportDirectoryURL,
                includingPropertiesForKeys: [.creationDateKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return
        }
        let archives = entries.filter { $0.lastPathComponent.hasPrefix(prefix) }
        guard archives.count > maxQuarantineArchives else { return }
        let byOldestFirst = archives.map { archive in
            let creationDate =
                (try? archive.resourceValues(forKeys: [.creationDateKey]))?.creationDate
                ?? .distantPast
            return (url: archive, creationDate: creationDate)
        }.sorted { $0.creationDate < $1.creationDate }.map(\.url)
        let evictable = byOldestFirst.filter { $0.lastPathComponent != preservingFileName }
        for stale in evictable.prefix(archives.count - maxQuarantineArchives) {
            try? FileManager.default.removeItem(at: stale)
        }
    }

    nonisolated static var unsavedIncidentAnchorURL: URL {
        supportDirectoryURL.appending(path: "session-state.unsaved.incident")
    }
}
