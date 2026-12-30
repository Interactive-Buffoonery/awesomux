@testable import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

enum QuitDuringReplacementCase: String, CaseIterable {
    case waitForReplacement = "terminationFlushWaitsForRecoveryReplacement"
    case boundStalledReplacement = "terminationFlushBoundsStalledRecoveryReplacement"
    case skipRevalidation = "terminationFlushDoesNotRevalidateDuringReplacement"
}

extension SessionPersistenceDomainTests.SessionPersistenceLoadTests {
    @Test(arguments: QuitDuringReplacementCase.allCases)
    func quitDuringReplacement(_ scenario: QuitDuringReplacementCase) async throws {
        switch scenario {
        case .waitForReplacement: try await waitForReplacement()
        case .boundStalledReplacement: try await boundStalledReplacement()
        case .skipRevalidation: try await skipRevalidation()
        }
    }

    private func waitForReplacement() async throws {
        try await Self.withTemporarySupportDirectoryAsync { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try Data("{not-json".utf8).write(to: snapshotURL)
            let loadResult = SessionPersistence.load()
            let warning = try #require(loadResult.recoveryWarning)
            let replacementStore = SessionStore(
                restoring: Self.snapshot(groupName: "durable replacement")
            )
            let writerStarted = DispatchSemaphore(value: 0)
            let permitWriterToFinish = DispatchSemaphore(value: 0)

            let replacementTask = Task {
                await SessionPersistence.replaceSnapshotAfterRecovery(
                    with: replacementStore,
                    warning: warning,
                    snapshotWriter: Self.gatedWriter(started: writerStarted, release: permitWriterToFinish, url: snapshotURL)
                )
            }
            let writerDidStart = await waitForWriter(writerStarted)
            guard writerDidStart else {
                permitWriterToFinish.signal()
                _ = await replacementTask.value
                return
            }

            _ = SessionPersistence.flush(
                SessionStore(restoring: Self.snapshot(groupName: "quit-time state")),
                whileWaitingForRecoveryWrite: {
                    permitWriterToFinish.signal()
                }
            )

            let durableSnapshot = try SessionSnapshot.decode(
                from: Data(contentsOf: snapshotURL)
            )
            #expect(durableSnapshot.groups.map(\.name) == ["quit-time state"])
            try await replacementTask.value.get()
        }
    }

    private func boundStalledReplacement() async throws {
        try await Self.withTemporarySupportDirectoryAsync { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try Data("{not-json".utf8).write(to: snapshotURL)
            let warning = try #require(SessionPersistence.load().recoveryWarning)
            let writerStarted = DispatchSemaphore(value: 0)
            let permitWriterToFinish = DispatchSemaphore(value: 0)
            let replacementTask = Task {
                await SessionPersistence.replaceSnapshotAfterRecovery(
                    with: SessionStore(restoring: Self.snapshot(groupName: "replacement")),
                    warning: warning,
                    snapshotWriter: { _ in
                        writerStarted.signal()
                        guard permitWriterToFinish.wait(timeout: .now() + 5) == .success else {
                            Issue.record("flush did not return before the stalled-writer watchdog expired")
                            return .failure(.writeFailed)
                        }
                        return .success(())
                    }
                )
            }
            let writerDidStart = await waitForWriter(writerStarted)
            guard writerDidStart else {
                permitWriterToFinish.signal()
                _ = await replacementTask.value
                return
            }

            let flushResult = SessionPersistence.flush(
                SessionStore(restoring: Self.snapshot(groupName: "quit-time state")),
                recoveryWriteWaitTimeout: 0.01
            )

            guard case .failure(.writeFailed) = flushResult else {
                Issue.record("expected a timed-out recovery write failure")
                permitWriterToFinish.signal()
                _ = await replacementTask.value
                return
            }
            #expect(try Self.unsavedArchives(in: tempDir).isEmpty)
            permitWriterToFinish.signal()
            _ = await replacementTask.value
            #expect(!FileManager.default.fileExists(atPath: tempDir.appending(path: "session-state.unsaved.incident").path))
        }
    }

    private func skipRevalidation() async throws {
        try await Self.withTemporarySupportDirectoryAsync { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try Data("{not-json".utf8).write(to: snapshotURL)
            let loadResult = SessionPersistence.load()
            let warning = try #require(loadResult.recoveryWarning)
            #expect(SessionPersistence.hasOutstandingRecoveryReplacement == false)

            let replacementStore = SessionStore(
                restoring: Self.snapshot(groupName: "durable replacement")
            )
            let writerStarted = DispatchSemaphore(value: 0)
            let permitWriterToFinish = DispatchSemaphore(value: 0)

            let replacementTask = Task {
                await SessionPersistence.replaceSnapshotAfterRecovery(
                    with: replacementStore,
                    warning: warning,
                    snapshotWriter: Self.gatedWriter(started: writerStarted, release: permitWriterToFinish, url: snapshotURL)
                )
            }
            let writerDidStart = await waitForWriter(writerStarted)
            guard writerDidStart else {
                permitWriterToFinish.signal()
                _ = await replacementTask.value
                return
            }

            // The write is in flight, so the terminate path must know to flush
            // even though the next line opts out of automatic persistence.
            #expect(SessionPersistence.hasOutstandingRecoveryReplacement)
            SessionPersistence.restoreWorkspacesDidTurnOff()

            let flushResult = SessionPersistence.flush(
                SessionStore(restoring: Self.snapshot(groupName: "quit-time state")),
                whileWaitingForRecoveryWrite: {
                    permitWriterToFinish.signal()
                }
            )

            // The gate transferred rather than being replaced by a fresh
            // warning ID mid-flight, so the quit-time state reached the live
            // file instead of being parked in an archive.
            #expect(throws: Never.self) { try flushResult.get() }
            let durableSnapshot = try SessionSnapshot.decode(
                from: Data(contentsOf: snapshotURL)
            )
            #expect(durableSnapshot.groups.map(\.name) == ["quit-time state"])
            #expect(try Self.unsavedArchives(in: tempDir).isEmpty)
            try await replacementTask.value.get()
            #expect(SessionPersistence.hasOutstandingRecoveryReplacement == false)
        }
    }

    private func waitForWriter(_ writerStarted: DispatchSemaphore) async -> Bool {
        return await awaitValue(fallback: false) { continuation in
            DispatchQueue.global().async {
                let started = writerStarted.wait(timeout: .now() + 30) == .success
                #expect(started)
                continuation.resume(returning: started)
            }
        }
    }

    nonisolated private static func gatedWriter(
        started writerStarted: DispatchSemaphore, release permitWriterToFinish: DispatchSemaphore, url snapshotURL: URL
    ) -> @Sendable (SessionSnapshot) -> Result<Void, SessionPersistence.RecoverySnapshotReplacementError> {
        return { snapshot in
            writerStarted.signal()
            guard permitWriterToFinish.wait(timeout: .now() + 30) == .success else {
                Issue.record("Writer release did not arrive within 30 seconds")
                return .failure(.writeFailed)
            }
            do {
                try JSONEncoder().encode(snapshot).write(
                    to: snapshotURL,
                    options: .atomic
                )
                return .success(())
            } catch {
                return .failure(.writeFailed)
            }
        }
    }
}

// Turning "Restore workspaces" off re-arms `hasValidatedSnapshotOnDisk`.
// Once the terminate path started flushing for an outstanding replacement
// (#334), that latch sent `flush` back through `load()`, which clears the
// gate on its first line and re-derives a NEW warning ID — so the
// completing write no longer matched, the gate transfer was skipped, and
// the approved replacement was reported `.warningNotActive`.
