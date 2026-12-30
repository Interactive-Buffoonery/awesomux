@testable import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

enum FailedReplacementCanRetryCase: String, CaseIterable {
    case retryFailedReplacement = "failedExplicitReplacementRetainsGateAndCanRetry"
    case explicitReplacementIOFailureRetainsGate
}

extension SessionPersistenceDomainTests.SessionPersistenceLoadTests {
    @Test(arguments: FailedReplacementCanRetryCase.allCases)
    func failedReplacementCanRetry(_ scenario: FailedReplacementCanRetryCase) async throws {
        switch scenario {
        case .retryFailedReplacement: try await retryFailedReplacement()
        case .explicitReplacementIOFailureRetainsGate: try await explicitReplacementIOFailureRetainsGate()
        }
    }

    private func retryFailedReplacement() async throws {
        try await Self.withTemporarySupportDirectoryAsync { tempDir in
            let snapshotURL = tempDir.appending(path: "session-state.json")
            let corruptedData = Data("{not-json".utf8)
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            try corruptedData.write(to: snapshotURL)
            let loadResult = SessionPersistence.load()
            let warning = try #require(loadResult.recoveryWarning)

            let oversizedWorkingDirectory = String(
                repeating: "x",
                count: SessionPersistence.maxSnapshotBytes
            )
            let oversizedPane = TerminalPane(
                title: "shell",
                workingDirectory: oversizedWorkingDirectory,
                executionPlan: .local
            )
            let oversizedSession = TerminalSession(
                title: "shell",
                workingDirectory: oversizedWorkingDirectory,
                layout: .pane(oversizedPane),
                activePaneID: oversizedPane.id
            )
            let oversizedStore = SessionStore(
                groups: [SessionGroup(name: "oversized", sessions: [oversizedSession])]
            )

            guard
                case .failure(.snapshotTooLarge) = await SessionPersistence.replaceSnapshotAfterRecovery(
                    with: oversizedStore,
                    warning: warning
                )
            else {
                Issue.record("expected an oversized recovery replacement failure")
                return
            }
            _ = SessionPersistence.flush(
                SessionStore(restoring: Self.snapshot(groupName: "must stay blocked"))
            )
            #expect(try Data(contentsOf: snapshotURL) == corruptedData)

            try await SessionPersistence.replaceSnapshotAfterRecovery(
                with: SessionStore(restoring: Self.snapshot(groupName: "retry")),
                warning: warning
            )
            .get()
            let savedSnapshot = try SessionSnapshot.decode(from: Data(contentsOf: snapshotURL))
            #expect(savedSnapshot.groups.map(\.name) == ["retry"])
        }
    }

    private func explicitReplacementIOFailureRetainsGate() async throws {
        try await Self.withTemporarySupportDirectoryAsync { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let snapshotURL = tempDir.appending(path: "session-state.json", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: snapshotURL,
                withIntermediateDirectories: false
            )
            let loadResult = SessionPersistence.load()
            let warning = try #require(loadResult.recoveryWarning)
            let replacementStore = SessionStore(
                restoring: Self.snapshot(groupName: "replacement")
            )

            guard
                case .failure(.writeFailed) = await SessionPersistence.replaceSnapshotAfterRecovery(
                    with: replacementStore,
                    warning: warning
                )
            else {
                Issue.record("expected an I/O recovery replacement failure")
                return
            }
            _ = SessionPersistence.flush(replacementStore)
            var isDirectory: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: snapshotURL.path, isDirectory: &isDirectory))
            #expect(isDirectory.boolValue)

            try FileManager.default.removeItem(at: snapshotURL)
            try await SessionPersistence.replaceSnapshotAfterRecovery(
                with: replacementStore,
                warning: warning
            )
            .get()
            let savedSnapshot = try SessionSnapshot.decode(from: Data(contentsOf: snapshotURL))
            #expect(savedSnapshot.groups.map(\.name) == ["replacement"])
        }
    }
}
