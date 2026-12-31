import AwesoMuxConfig
import AwesoMuxCore
import Darwin
import Foundation
import SecureFileIO
import os

enum RecoverySnapshotWriteOutcome: Sendable {
    case success
    case snapshotTooLarge
    case writeFailed
}

enum RecoverySnapshotWriteWaitResult {
    case completed(warningID: UUID, outcome: RecoverySnapshotWriteOutcome)
    case idle
    case timedOut
}

final class RecoverySnapshotWriteCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var completionSignal = DispatchSemaphore(value: 0)
    private var warningID: UUID?
    private var writeIsActive = false
    private var outcome: RecoverySnapshotWriteOutcome?
    private var gateTransferOutcome: RecoverySnapshotWriteOutcome?
    private var didTimeOut = false

    func beginWrite(for warningID: UUID) {
        lock.lock()
        self.warningID = warningID
        writeIsActive = true
        outcome = nil
        gateTransferOutcome = nil
        didTimeOut = false
        completionSignal = DispatchSemaphore(value: 0)
        lock.unlock()
    }

    func finishWrite(with outcome: RecoverySnapshotWriteOutcome) {
        lock.lock()
        self.outcome = outcome
        writeIsActive = false
        let signal = completionSignal
        lock.unlock()
        signal.signal()
    }

    var hasActiveWrite: Bool {
        lock.lock()
        defer { lock.unlock() }
        return writeIsActive
    }

    var hasTimedOutWrite: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didTimeOut
    }

    func waitForCompletion(timeout: TimeInterval) -> RecoverySnapshotWriteWaitResult {
        lock.lock()
        guard writeIsActive else {
            defer { lock.unlock() }
            return completedWriteResult()
        }
        let signal = completionSignal
        lock.unlock()

        let waitResult = signal.wait(timeout: .now() + max(0, timeout))

        lock.lock()
        defer { lock.unlock() }
        if waitResult == .timedOut, writeIsActive {
            didTimeOut = true
            return .timedOut
        }
        return completedWriteResult()
    }

    private func completedWriteResult() -> RecoverySnapshotWriteWaitResult {
        guard let warningID, let outcome else { return .idle }
        return .completed(warningID: warningID, outcome: outcome)
    }

    func transferGate(
        for warningID: UUID,
        latestWriteOutcome: RecoverySnapshotWriteOutcome
    ) {
        lock.lock()
        if self.warningID == warningID {
            gateTransferOutcome = latestWriteOutcome
        }
        lock.unlock()
    }

    func transferredGateOutcome(for warningID: UUID) -> RecoverySnapshotWriteOutcome? {
        lock.lock()
        defer { lock.unlock() }
        guard self.warningID == warningID else { return nil }
        return gateTransferOutcome
    }

    func timedOut(for warningID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return self.warningID == warningID && didTimeOut
    }

    func endTransaction(for warningID: UUID) {
        lock.lock()
        if self.warningID == warningID {
            self.warningID = nil
            writeIsActive = false
            outcome = nil
            gateTransferOutcome = nil
            didTimeOut = false
        }
        lock.unlock()
    }
}

@MainActor
enum SessionPersistence {
    nonisolated static let logger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "SessionPersistence"
    )

    nonisolated static let maxSnapshotBytes = 4 * 1024 * 1024
    nonisolated static let recoveryTerminationWaitTimeout: TimeInterval = 2
    /// Maximum `{`/`[` nesting depth tolerated before a snapshot is treated as
    /// pathological and quarantined WITHOUT being decoded. `TerminalPaneLayout`
    /// is an `indirect enum` whose `Codable` decode recurses per nested `split`;
    /// a deeply nested chain (well under `maxSnapshotBytes`) overflows the stack
    /// DURING decode — a SIGSEGV below `load()`'s `do/catch` that bypasses
    /// quarantine and crash-loops on every launch. Set far above any legit
    /// snapshot — the restore reducer already collapses layouts past depth 64,
    /// and each split level is ~3 braces in the encoded format — yet far below
    /// the recursion depth that overflows the stack, so we reject before decode
    /// is ever attempted.
    /// Kept below `TerminalSplit.maxDecodedSplitDepth` (in brace terms) so any
    /// snapshot that survives this pre-scan decodes fully and reaches the
    /// per-session use-time collapse, rather than tripping the model's decode
    /// guard and quarantining the whole snapshot — preserve that ordering.
    nonisolated static let maxSnapshotNestingDepth = 256
    // Not `private` so a test asserting "no write landed" can size its wait
    // against the real interval instead of a literal that goes stale silently.
    nonisolated static let debounceInterval: Duration = .milliseconds(500)
    static let displayOnlyTitleCheckpointInterval: Duration = .seconds(5)
    nonisolated static let jsonEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        // Sorted keys keep the digest stable if any Dictionary ever enters
        // the persisted graph — Swift's default JSONEncoder emits dictionary
        // keys in unspecified order, which would silently defeat the
        // digest-based write-skip without any visible failure.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
    nonisolated static let jsonEncoderLock = NSLock()
    nonisolated static let lastWrittenDigestLock = NSLock()
    // Guards `environment`: the `supportDirectoryURL` getter is `nonisolated`
    // and read from the detached write Task, while `withTemporarySupportDirectory`
    // mutates it from the MainActor. Without this lock the `nonisolated(unsafe)`
    // annotation would be promising a synchronization the code doesn't provide.
    nonisolated static let environmentLock = NSLock()
    // Serializes marker reads and writes between the MainActor flush path and
    // the detached debounced-write completion, so a stale save success cannot
    // interleave with an incident's anchor being created.
    nonisolated static let unsavedIncidentAnchorLock = NSLock()
    nonisolated static let archiveDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ssZ"
        return formatter
    }()
    struct Environment: Sendable {
        var supportDirectoryURL: URL
        var sleep: @Sendable (Duration) async throws -> Void = { try await ContinuousClock().sleep(for: $0) }
        var beforeAutomaticWrite: @Sendable () async -> Void = {}
    }

    nonisolated(unsafe) static var environment = Environment(
        supportDirectoryURL: AppRuntimeProfile.current.supportDirectoryURL
    )
    // Readable by tests so a deliberately stalled writer can be drained.
    static var pendingWrite: Task<Void, Never>?
    enum SaveReason {
        case structural
        case displayOnlyTitle
    }

    static var scheduledCheckpoint: (reason: SaveReason, task: Task<Void, Never>)?
    struct Checkpoint: Sendable {
        var snapshot: SessionSnapshot
        var capturedAt: Date
        var completion: (@MainActor @Sendable (Result<Void, RecoverySnapshotReplacementError>) -> Void)?
    }
    static var latestCheckpoint: Checkpoint?

    static func cancelAutomaticWrites() {
        scheduledCheckpoint?.task.cancel()
        scheduledCheckpoint = nil
        latestCheckpoint = nil
        pendingWrite?.cancel()
        pendingWrite = nil
    }
    /// Non-nil = a snapshot on disk is protected against automatic writes.
    ///
    /// The sites that raise it cancel scheduled and in-flight writes through this `didSet`
    /// rather than each doing it themselves: `save` hands its captured snapshot
    /// to a detached task that cannot re-read this flag from off the MainActor,
    /// so a warning raised anywhere inside the debounce window would otherwise
    /// leave that whole window plus its write free to land on the protected
    /// snapshot. Cancellation is the one signal `writeSnapshot` re-checks inside
    /// its lock — but only up to that check, so a warning landing between it and
    /// the write still loses.
    ///
    /// Cancellation-only is a deliberate ceiling. Closing the remaining
    /// check-to-write gap means taking `lastWrittenDigestLock` here, which is
    /// held across the file write, so the MainActor would block on disk I/O.
    /// Every raise site is still textually inside `load()`, but `load()` is no
    /// longer launch-only: it now also runs mid-session against a live
    /// `SessionStore`, from `validateSnapshotOnDiskIfNeeded` and from
    /// `validateSnapshotForNewlyEnabledRestore`. Neither widens this ceiling.
    /// The first runs only while `hasValidatedSnapshotOnDisk` is false. Both
    /// sites that clear that latch cancel automatic writes in the same breath —
    /// `restoreWorkspacesDidTurnOff` and `resetWriteState` — so a false latch
    /// means no debounced write is outstanding. The second cancels
    /// automatic writes before re-entering `load()`.
    ///
    /// What neither can stop is a write already past the cancellation check
    /// inside `writeSnapshot`'s lock while `load()` reads and archives. Closing
    /// that means holding `lastWrittenDigestLock` from the MainActor across a
    /// file write, which is the trade being declined. Note this covers the
    /// debounced write only: the synchronous terminate write and the detached
    /// recovery replacement are held off by different invariants.
    static var blockedRecoveryWarningID: UUID? {
        didSet {
            guard blockedRecoveryWarningID != nil else { return }
            cancelAutomaticWrites()
        }
    }
    static var activeRecoveryReplacementWarningID: UUID?
    /// False until `load` has inspected whatever is on disk. See
    /// `validateSnapshotOnDiskIfNeeded`.
    static var hasValidatedSnapshotOnDisk = false
    /// Retains the warning for the active gate so save completions and the
    /// settings toggle can surface a warning raised by any validation path.
    static var lastRaisedRecoveryWarning: SessionRecoveryWarning?
    static var activeRecoveryWarning: SessionRecoveryWarning? {
        guard lastRaisedRecoveryWarning?.id == blockedRecoveryWarningID else { return nil }
        return lastRaisedRecoveryWarning
    }

    nonisolated static let recoveryWriteCoordinator = RecoverySnapshotWriteCoordinator()
    nonisolated(unsafe) static var digestWriteGate = StableDataDigestWriteGate()

    struct LoadResult {
        var store: SessionStore
        var recoveryWarning: SessionRecoveryWarning?
    }

    enum RecoverySnapshotReplacementError: Error, Equatable {
        case warningNotActive
        case snapshotTooLarge
        case writeFailed
    }

    struct SessionRecoveryWarning: Identifiable {

        let id = UUID()
        let kind: Kind
        let protectedSnapshotIdentity: SecureFileIdentity?

        init(
            kind: Kind,
            protectedSnapshotIdentity: SecureFileIdentity? = nil
        ) {
            self.kind = kind
            self.protectedSnapshotIdentity = protectedSnapshotIdentity
        }

        var archivedSnapshotURL: URL? {
            switch kind {
            case let .archivedSnapshot(url, _),
                let .snapshotConflict(url, _),
                let .sanitizedRestore(_, url, _):
                return url
            }
        }

        var archiveError: String? {
            switch kind {
            case let .archivedSnapshot(_, error),
                let .snapshotConflict(_, error),
                let .sanitizedRestore(_, _, error):
                return error
            }
        }

        var sanitizationSummary: SessionRestoreSanitizationSummary? {
            guard case let .sanitizedRestore(summary, _, _) = kind else {
                return nil
            }
            return summary
        }

        var preventsInitialSave: Bool {
            switch kind {
            case .archivedSnapshot, .snapshotConflict:
                true
            case let .sanitizedRestore(_, archivedSnapshotURL, archiveError):
                // Only let the cleaned state overwrite the live snapshot once
                // the dirty original is safely archived and the live path still
                // names the file that was opened. Otherwise a replacement may
                // be the only remaining copy of the user's data.
                archivedSnapshotURL == nil || archiveError != nil
            }
        }

        var permitsWritesAfterAcknowledgement: Bool {
            guard case let .archivedSnapshot(archivedSnapshotURL, archiveError) = kind else {
                return false
            }
            return archivedSnapshotURL != nil
                && archiveError == nil
                && protectedSnapshotIdentity != nil
        }
    }
}


extension SessionPersistence.SessionRecoveryWarning {
    enum Kind {
        case archivedSnapshot(archivedSnapshotURL: URL?, archiveError: String?)
        case snapshotConflict(archivedSnapshotURL: URL?, archiveError: String?)
        case sanitizedRestore(
            summary: SessionRestoreSanitizationSummary,
            archivedSnapshotURL: URL?,
            archiveError: String?
            )
        }
}
