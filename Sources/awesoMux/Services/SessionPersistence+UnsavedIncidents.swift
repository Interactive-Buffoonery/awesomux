import AwesoMuxConfig
import AwesoMuxCore
import Darwin
import Foundation
import SecureFileIO
import os

extension SessionPersistence {
    /// What the incident marker currently records. `legacy` covers a missing
    /// or unreadable marker and a stale anchor whose archive vanished: any
    /// state where an incident that predates the marker mechanism may already
    /// have archives on disk.
    nonisolated private enum UnsavedIncidentAnchorState {
        case anchor(fileName: String, markerCreatedAt: Date?)
        case resolved
        case legacy
    }

    /// Written in place of an anchor when the incident resolves, so the
    /// resolution boundary survives on disk. Deleting the marker instead would
    /// be indistinguishable from a pre-marker incident, and the next incident
    /// would re-pin the earliest leftover from an already-resolved one.
    nonisolated private static let resolvedUnsavedIncidentMarkerContent = "resolved"

    // Call with `unsavedIncidentAnchorLock` held.
    nonisolated private static func readUnsavedIncidentAnchorState() -> UnsavedIncidentAnchorState {
        guard
            let contents = try? SecureFileReader.read(
                at: unsavedIncidentAnchorURL,
                maximumBytes: 256,
                symlinkPolicy: .rejectFinalComponent
            ),
            let text = String(data: contents.data, encoding: .utf8)
        else {
            return .legacy
        }
        guard text != resolvedUnsavedIncidentMarkerContent else {
            return .resolved
        }
        guard
            text.hasPrefix("session-state.unsaved-"),
            text.hasSuffix(".json"),
            !text.contains("/"),
            (try? SecureFileReader.open(
                at: supportDirectoryURL.appending(path: text),
                symlinkPolicy: .rejectFinalComponent
            )) != nil
        else {
            return .legacy
        }
        let attributes = try? FileManager.default.attributesOfItem(
            atPath: unsavedIncidentAnchorURL.path
        )
        return .anchor(
            fileName: text,
            markerCreatedAt: attributes?[.creationDate] as? Date
        )
    }

    nonisolated static func ensureUnsavedIncidentAnchor(for archiveURL: URL) -> String? {
        unsavedIncidentAnchorLock.lock()
        defer { unsavedIncidentAnchorLock.unlock() }
        let fileName: String
        switch readUnsavedIncidentAnchorState() {
        case let .anchor(existing, _):
            return existing
        case .resolved:
            // The previous incident resolved; the archive just written starts
            // a new one and pins its own first capture.
            fileName = archiveURL.lastPathComponent
        case .legacy:
            // No marker ever recorded — an incident already under way when the
            // marker shipped — so pin its earliest surviving capture (#339)
            // rather than the archive just written.
            fileName = oldestUnsavedArchiveFileName() ?? archiveURL.lastPathComponent
        }
        do {
            try FileManager.default.writeOwnerOnlyFile(
                at: unsavedIncidentAnchorURL,
                contents: Data(fileName.utf8)
            )
            return fileName
        } catch {
            logger.error(
                "failed to record the current unsaved-session incident: \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    nonisolated private static func oldestUnsavedArchiveFileName() -> String? {
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: supportDirectoryURL,
                includingPropertiesForKeys: [.creationDateKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return nil
        }
        return
            entries
            .filter { $0.lastPathComponent.hasPrefix("session-state.unsaved-") }
            .min { lhs, rhs in
                let left =
                    (try? lhs.resourceValues(forKeys: [.creationDateKey]))?.creationDate
                    ?? .distantPast
                let right =
                    (try? rhs.resourceValues(forKeys: [.creationDateKey]))?.creationDate
                    ?? .distantPast
                return left < right
            }?
            .lastPathComponent
    }

    /// Only a successful save whose snapshot was captured *after* the marker
    /// was written may resolve the incident. A detached debounced write can
    /// outlive a failed quit-time flush by a wide margin, and its stale
    /// success must not drop the newer incident's pin — subsequent pruning
    /// would evict the first archive of that still-unresolved incident.
    nonisolated static func clearUnsavedIncidentAnchor(
        after result: Result<Void, RecoverySnapshotReplacementError>,
        resolvedSnapshotCapturedAt captureDate: Date
    ) {
        guard case .success = result else { return }
        unsavedIncidentAnchorLock.lock()
        defer { unsavedIncidentAnchorLock.unlock() }
        guard
            case let .anchor(_, markerCreatedAt) = readUnsavedIncidentAnchorState(),
            let markerCreatedAt,
            markerCreatedAt <= captureDate
        else {
            return
        }
        do {
            try FileManager.default.writeOwnerOnlyFile(
                at: unsavedIncidentAnchorURL,
                contents: Data(resolvedUnsavedIncidentMarkerContent.utf8)
            )
        } catch {
            logger.error(
                "failed to clear the resolved unsaved-session incident: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    nonisolated static func encodeSnapshot(_ snapshot: SessionSnapshot) throws -> Data {
        jsonEncoderLock.lock()
        defer { jsonEncoderLock.unlock() }
        return try jsonEncoder.encode(snapshot)
    }

    nonisolated static func updateLastWrittenDigest(_ digest: StableDataDigest) {
        lastWrittenDigestLock.lock()
        defer { lastWrittenDigestLock.unlock() }
        digestWriteGate.recordWritten(digest)
    }

    static func withTemporarySupportDirectory<T>(
        _ url: URL,
        operation: () throws -> T
    ) rethrows -> T {
        let previousEnvironment = readEnvironment()
        resetWriteState()
        writeEnvironment(Environment(supportDirectoryURL: url))
        defer {
            resetWriteState()
            writeEnvironment(previousEnvironment)
            resetWriteState()
        }
        return try operation()
    }

    static func withTemporarySupportDirectoryAsync<T>(
        _ url: URL,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await ContinuousClock().sleep(for: $0) },
        beforeAutomaticWrite: @escaping @Sendable () async -> Void = {},
        operation: () async throws -> T
    ) async rethrows -> T {
        let previousEnvironment = readEnvironment()
        resetWriteState()
        writeEnvironment(Environment(supportDirectoryURL: url, sleep: sleep, beforeAutomaticWrite: beforeAutomaticWrite))
        defer {
            resetWriteState()
            writeEnvironment(previousEnvironment)
            resetWriteState()
        }
        return try await operation()
    }

    nonisolated static func readEnvironment() -> Environment {
        environmentLock.lock()
        defer { environmentLock.unlock() }
        return environment
    }

    nonisolated private static func writeEnvironment(_ newValue: Environment) {
        environmentLock.lock()
        defer { environmentLock.unlock() }
        environment = newValue
    }

    static func resetWriteState() {
        cancelAutomaticWrites()
        lastWrittenDigestLock.lock()
        digestWriteGate = StableDataDigestWriteGate()
        lastWrittenDigestLock.unlock()
        blockedRecoveryWarningID = nil
        // A support-directory swap makes a different file authoritative, so
        // every piece of per-file state has to go with it. Otherwise the validation
        // latch would tell the next suite a file it has never read is checked.
        activeRecoveryReplacementWarningID = nil
        hasValidatedSnapshotOnDisk = false
        lastRaisedRecoveryWarning = nil
    }

    nonisolated static var snapshotURL: URL {
        supportDirectoryURL.appending(path: "session-state.json")
    }

    nonisolated static var supportDirectoryURL: URL {
        readEnvironment().supportDirectoryURL
    }
}
