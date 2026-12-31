@testable import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

enum RecoveryGateFlowCase: String, CaseIterable {
    case recoveryGateCancelsAlreadyScheduledWrite
    case blockFlushUntilAcknowledged = "successfulArchiveBlocksFlushUntilAcknowledged"
    case archiveUnsavedOnQuit = "blockedTerminationFlushArchivesUnsavedSession"
    case acknowledgementSchedulesCatchUpSave
    case blockedSaveReportsRecoveryWarning
}

extension SessionPersistenceDomainTests.SessionPersistenceLoadTests {
    @Test(arguments: RecoveryGateFlowCase.allCases)
    func recoveryGateFlow(_ scenario: RecoveryGateFlowCase) async throws {
        switch scenario {
        case .recoveryGateCancelsAlreadyScheduledWrite: try await recoveryGateCancelsAlreadyScheduledWrite()
        case .blockFlushUntilAcknowledged: try blockFlushUntilAcknowledged()
        case .archiveUnsavedOnQuit: try archiveUnsavedOnQuit()
        case .acknowledgementSchedulesCatchUpSave: try await acknowledgementSchedulesCatchUpSave()
        case .blockedSaveReportsRecoveryWarning: try blockedSaveReportsRecoveryWarning()
        }
    }

    private func recoveryGateCancelsAlreadyScheduledWrite() async throws {
        let directory = try TemporaryDirectory(prefix: "recovery-gate-cancellation")
        let scheduler = TestScheduler()
        let writeGate = AsyncGate()
        defer { writeGate.open() }
        try await SessionPersistence.withTemporarySupportDirectoryAsync(
            directory.url,
            sleep: { await scheduler.wait(for: $0) },
            beforeAutomaticWrite: { await writeGate.wait() },
            operation: {
                SessionPersistence.save(
                    SessionStore(restoring: Self.snapshot(groupName: "in flight"))
                ) { _ in Issue.record("cancelled write completed") }
                #expect(await waitUntil { scheduler.sleeperCount == 1 })
                scheduler.advanceOneCycle()
                #expect(await waitUntil { writeGate.waiterCount == 1 })
                let pendingWrite = try #require(SessionPersistence.pendingWrite)
                #expect(!pendingWrite.isCancelled)

                let snapshotURL = directory.url.appending(path: "session-state.json")
                let corruptedData = Data("{not-json".utf8)
                try corruptedData.write(to: snapshotURL)
                let result = SessionPersistence.load()
                #expect(result.recoveryWarning?.preventsInitialSave == true)
                #expect(pendingWrite.isCancelled)
                #expect(SessionPersistence.pendingWrite == nil)

                writeGate.open()
                await pendingWrite.value
                #expect(try Data(contentsOf: snapshotURL) == corruptedData)
            })
    }

    private func blockFlushUntilAcknowledged() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let snapshotURL = tempDir.appending(path: "session-state.json")
            let corruptedData = Data("{not-json".utf8)
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            try corruptedData.write(to: snapshotURL)

            let protectedResult = SessionPersistence.load()
            #expect(protectedResult.recoveryWarning?.preventsInitialSave == true)

            _ = SessionPersistence.flush(
                SessionStore(restoring: Self.snapshot(groupName: "must not overwrite"))
            )
            #expect(try Data(contentsOf: snapshotURL) == corruptedData)

            SessionPersistence.acknowledgeRecoveryWarning(
                try #require(protectedResult.recoveryWarning),
                thenSaving: nil
            )

            _ = SessionPersistence.flush(
                SessionStore(restoring: Self.snapshot(groupName: "after recovery"))
            )
            let savedSnapshot = try SessionSnapshot.decode(
                from: Data(contentsOf: snapshotURL)
            )
            #expect(savedSnapshot.groups.map(\.name) == ["after recovery"])
            // Exactly one: the blocked flush above parked its state, and the
            // successful one after acknowledgement did not. A quit-time net
            // that fired on success too would make that assertion prove nothing.
            #expect(try Self.unsavedArchives(in: tempDir).count == 1)
        }
    }

    private func archiveUnsavedOnQuit() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let snapshotURL = tempDir.appending(path: "session-state.json")
            let corruptedData = Data("{not-json".utf8)
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            try corruptedData.write(to: snapshotURL)

            let protectedResult = SessionPersistence.load()
            #expect(protectedResult.recoveryWarning?.preventsInitialSave == true)

            let flushResult = SessionPersistence.flush(
                SessionStore(restoring: Self.snapshot(groupName: "unsaved at quit"))
            )

            guard case .failure(.warningNotActive) = flushResult else {
                Issue.record("expected the recovery gate to refuse the live snapshot write")
                return
            }
            // The gate's whole job: the protected bytes are untouched.
            #expect(try Data(contentsOf: snapshotURL) == corruptedData)

            // Asserted against the directory this test owns, not a recomputed
            // `supportDirectoryURL`: a concurrent suite swapping the
            // process-wide environment mid-flush then reads as a failure here
            // rather than as a pass on somebody else's write (awesomux#325).
            let archives = try Self.unsavedArchives(in: tempDir)
            #expect(archives.count == 1)
            let archiveURL = try #require(archives.first)
            let parked = try SessionSnapshot.decode(from: Data(contentsOf: archiveURL))
            #expect(parked.groups.map(\.name) == ["unsaved at quit"])
            // It mirrors the same cwds the live snapshot would, so same mode.
            let permissions =
                try FileManager.default
                .attributesOfItem(atPath: archiveURL.path)[.posixPermissions] as? NSNumber
            #expect(permissions?.int16Value == 0o600)
        }
    }

    private func acknowledgementSchedulesCatchUpSave() async throws {
        let directory = try TemporaryDirectory(prefix: "recovery-acknowledgement")
        let scheduler = TestScheduler()
        try await SessionPersistence.withTemporarySupportDirectoryAsync(
            directory.url, sleep: { await scheduler.wait(for: $0) },
            operation: {
                let snapshotURL = directory.url.appending(path: "session-state.json")
                try Data("{not-json".utf8).write(to: snapshotURL)
                let warning = try #require(SessionPersistence.load().recoveryWarning)
                let completed = EventRecorder<Void>()
                let acknowledged = SessionPersistence.acknowledgeRecoveryWarning(
                    warning, thenSaving: SessionStore(restoring: Self.snapshot(groupName: "acknowledged")),
                    completion: { _ in Task { await completed.record(()) } }
                )
                #expect(acknowledged)
                try #require(await waitUntil { scheduler.sleeperCount == 1 })
                scheduler.advanceOneCycle()
                try #require(await completed.waitForCount(1, deadline: .seconds(3)))
                let saved = try SessionSnapshot.decode(from: Data(contentsOf: snapshotURL))
                #expect(saved.groups.map(\.name) == ["acknowledged"])
            })
    }

    private func blockedSaveReportsRecoveryWarning() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let original = Data("{not-json".utf8)
            try original.write(to: snapshotURL)
            let store = SessionStore(restoring: Self.snapshot(groupName: "current"))
            var completions = 0
            for _ in 0..<2 {
                SessionPersistence.save(store) { result in
                    if case .failure(.warningNotActive) = result { completions += 1 }
                }
            }
            #expect(completions == 2)
            let warning = try #require(SessionPersistence.activeRecoveryWarning)
            #expect(warning.preventsInitialSave)
            #expect(try Data(contentsOf: snapshotURL) == original)
            #expect(try Data(contentsOf: #require(warning.archivedSnapshotURL)) == original)
        }
    }
}

// A blocked flush used to be the end of the session: `.warningNotActive`
// went back to a `@discardableResult` call site during teardown and the
// state was gone. The gate must still refuse the live file, but the state
// has to land somewhere a user can get it back from.

// Launching with "Restore workspaces" off never goes through `load`, so a
// save afterwards — from the settings toggle, or from the store-owned title
// callback that no view modifier can see — overwrote whatever was on disk
// with no archive and no gate. The one bypass that skipped every
// protection at once.
//
// Drives `save` rather than the validation helper on purpose: the helper
// could be correct while nothing called it. `save` is where every writer
// actually arrives.

// `save` hands its captured snapshot to a detached task that cannot re-read
// the setting. Turning restore off left that write free to land on the
// snapshot the opt-out exists to preserve.

// Releasing the gate is not persistence. `replaceSnapshotAfterRecovery`
// always knew that; acknowledgement left the state waiting for whatever
// unrelated mutation happened to schedule a write next.
