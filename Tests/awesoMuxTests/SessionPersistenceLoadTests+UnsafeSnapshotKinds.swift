@testable import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

enum UnsafeSnapshotKindsCase: String, CaseIterable {
    case finalComponentSymlinkIsRejected
    case fifoSnapshotIsRejectedWithoutBlocking
    case snapshotOneByteAboveCapIsRejected
    case preserveSnapshotAboveCap = "writerPreservesExistingSnapshotWhenStateExceedsCap"
}

extension SessionPersistenceDomainTests.SessionPersistenceLoadTests {
    @Test(arguments: UnsafeSnapshotKindsCase.allCases)
    func unsafeSnapshotKinds(_ scenario: UnsafeSnapshotKindsCase) throws {
        switch scenario {
        case .finalComponentSymlinkIsRejected: try finalComponentSymlinkIsRejected()
        case .fifoSnapshotIsRejectedWithoutBlocking: try fifoSnapshotIsRejectedWithoutBlocking()
        case .snapshotOneByteAboveCapIsRejected: try snapshotOneByteAboveCapIsRejected()
        case .preserveSnapshotAboveCap: try preserveSnapshotAboveCap()
        }
    }

    private func finalComponentSymlinkIsRejected() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let targetURL = tempDir.appending(path: "target.json")
            let targetData = try JSONEncoder().encode(Self.snapshot(groupName: "target"))
            try targetData.write(to: targetURL)
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try FileManager.default.createSymbolicLink(
                atPath: snapshotURL.path,
                withDestinationPath: targetURL.lastPathComponent
            )

            let result = SessionPersistence.load()

            guard case .archivedSnapshot = result.recoveryWarning?.kind else {
                Issue.record("expected unsafe snapshot warning")
                return
            }
            #expect(result.store.groups.isEmpty)
            #expect(try Data(contentsOf: targetURL) == targetData)
        }
    }

    private func fifoSnapshotIsRejectedWithoutBlocking() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try #require(mkfifo(snapshotURL.path, 0o600) == 0)

            let result = SessionPersistence.load()

            guard case .archivedSnapshot = result.recoveryWarning?.kind else {
                Issue.record("expected unsafe snapshot warning")
                return
            }
            #expect(result.store.groups.isEmpty)
        }
    }

    private func snapshotOneByteAboveCapIsRejected() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let snapshotURL = tempDir.appending(path: "session-state.json")
            _ = FileManager.default.createFile(atPath: snapshotURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: snapshotURL)
            try handle.truncate(atOffset: UInt64(SessionPersistence.maxSnapshotBytes + 1))
            try handle.close()

            let result = SessionPersistence.load()

            guard case let .archivedSnapshot(archiveURL, archiveError) = result.recoveryWarning?.kind else {
                Issue.record("expected oversized snapshot warning")
                return
            }
            #expect(result.store.groups.isEmpty)
            #expect(archiveURL == nil)
            #expect(archiveError != nil)
            #expect(FileManager.default.fileExists(atPath: snapshotURL.path))
            #expect(try Self.corruptedArchives(in: tempDir).isEmpty)
            #expect(result.recoveryWarning?.preventsInitialSave == true)
        }
    }

    private func preserveSnapshotAboveCap() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let snapshotURL = tempDir.appending(path: "session-state.json")
            let existingData = try Self.write(Self.snapshot(groupName: "existing"), to: tempDir)
            let oversizedWorkingDirectory = String(
                repeating: "x",
                count: SessionPersistence.maxSnapshotBytes
            )
            let pane = TerminalPane(
                title: "shell",
                workingDirectory: oversizedWorkingDirectory,
                executionPlan: .local
            )
            let session = TerminalSession(
                title: "shell",
                workingDirectory: oversizedWorkingDirectory,
                layout: .pane(pane),
                activePaneID: pane.id
            )
            let store = SessionStore(
                groups: [SessionGroup(name: "oversized", sessions: [session])]
            )

            let writeResult = SessionPersistence.flush(store)

            #expect(try Data(contentsOf: snapshotURL) == existingData)
            guard case .failure(.snapshotTooLarge) = writeResult else {
                Issue.record("expected oversized snapshot write failure")
                return
            }
        }
    }
}
