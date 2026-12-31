@testable import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

enum PathStateAtAcknowledgementCase: String, CaseIterable {
    case deletedSnapshotCanResumeSaving0
    case deletedSnapshotCanResumeSaving1
    case deletedSnapshotCanResumeSaving2
    case danglingSymlinkKeepsRecoveryGate
    case keepReplacementProtected = "acknowledgementKeepsWritesBlockedAfterPathReplacement"
}

extension SessionPersistenceDomainTests.SessionPersistenceLoadTests {
    @Test(arguments: PathStateAtAcknowledgementCase.allCases)
    func pathStateAtAcknowledgement(_ scenario: PathStateAtAcknowledgementCase) async throws {
        switch scenario {
        case .deletedSnapshotCanResumeSaving0, .deletedSnapshotCanResumeSaving1, .deletedSnapshotCanResumeSaving2:
            try resumeAfterDeletion(scenario)
        case .danglingSymlinkKeepsRecoveryGate: try danglingSymlinkKeepsRecoveryGate()
        case .keepReplacementProtected: try keepReplacementProtected()
        }
    }

    private func resumeAfterDeletion(_ scenario: PathStateAtAcknowledgementCase) throws {
        let kind =
            switch scenario {
            case .deletedSnapshotCanResumeSaving0: 0
            case .deletedSnapshotCanResumeSaving1: 1
            default: 2
            }
        try Self.withTemporarySupportDirectory { tempDir in
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try Self.write(Self.snapshot(groupName: kind == 2 ? "ops\u{202E}" : "original"), to: tempDir)
            if kind == 0 { try Data("{not-json".utf8).write(to: snapshotURL) }
            let result = SessionPersistence.load(afterSnapshotOpen: {
                if kind != 0 {
                    try FileManager.default.removeItem(at: snapshotURL)
                    try Data("replacement".utf8).write(to: snapshotURL, options: .atomic)
                }
            })
            let warning = try #require(result.recoveryWarning)
            #expect(SessionPersistence.activeRecoveryWarning?.id == warning.id)
            switch (kind, warning.kind) {
            case (0, .archivedSnapshot), (1, .snapshotConflict), (2, .sanitizedRestore): break
            default: Issue.record("unexpected recovery warning kind")
            }
            if kind != 0 {
                #expect(!SessionPersistence.acknowledgeRecoveryWarning(warning, thenSaving: nil))
                #expect(try Data(contentsOf: snapshotURL) == Data("replacement".utf8))
            }
            try FileManager.default.removeItem(at: snapshotURL)
            #expect(SessionPersistence.canAcknowledgeRecoveryWarning(warning))
            #expect(SessionPersistence.acknowledgeRecoveryWarning(warning, thenSaving: nil))
            #expect(SessionPersistence.activeRecoveryWarning == nil)
            let store = SessionStore(restoring: Self.snapshot(groupName: "resumed"))
            try SessionPersistence.flush(store).get()
            #expect(try SessionSnapshot.decode(from: Data(contentsOf: snapshotURL)).groups.map(\.name) == ["resumed"])
        }
    }

    private func danglingSymlinkKeepsRecoveryGate() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            try Data("{not-json".utf8).write(to: snapshotURL)
            let warning = try #require(SessionPersistence.load().recoveryWarning)
            try FileManager.default.removeItem(at: snapshotURL)
            try FileManager.default.createSymbolicLink(at: snapshotURL, withDestinationURL: tempDir.appending(path: "missing"))
            #expect(!SessionPersistence.canAcknowledgeRecoveryWarning(warning))
            #expect(!SessionPersistence.acknowledgeRecoveryWarning(warning, thenSaving: nil))
            #expect(SessionPersistence.activeRecoveryWarning?.id == warning.id)
        }
    }

    private func keepReplacementProtected() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let snapshotURL = tempDir.appending(path: "session-state.json")
            let corruptedData = Data("{not-json".utf8)
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            try corruptedData.write(to: snapshotURL)

            let protectedResult = SessionPersistence.load()
            let warning = try #require(protectedResult.recoveryWarning)
            #expect(warning.allowsAutomaticWritesAfterAcknowledgement)

            let replacementData = try JSONEncoder().encode(
                Self.snapshot(groupName: "replacement")
            )
            try FileManager.default.removeItem(at: snapshotURL)
            try replacementData.write(to: snapshotURL)

            #expect(!SessionPersistence.acknowledgeRecoveryWarning(warning, thenSaving: nil))
            _ = SessionPersistence.flush(
                SessionStore(restoring: Self.snapshot(groupName: "must stay blocked"))
            )

            #expect(try Data(contentsOf: snapshotURL) == replacementData)
        }
    }
}
