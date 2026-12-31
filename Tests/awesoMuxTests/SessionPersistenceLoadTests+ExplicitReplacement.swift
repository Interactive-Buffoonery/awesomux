@testable import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

enum ExplicitReplacementCase: String, CaseIterable {
    case replaceCorrupt = "blockedWarningCanBeExplicitlyReplacedFalse"
    case replaceSanitized = "blockedWarningCanBeExplicitlyReplacedTrue"
    case replaceUnsafePath = "explicitRecoveryAuthorizationReplacesUnsafePath"
}

extension SessionPersistenceDomainTests.SessionPersistenceLoadTests {
    @Test(arguments: ExplicitReplacementCase.allCases)
    func explicitReplacement(_ scenario: ExplicitReplacementCase) async throws {
        switch scenario {
        case .replaceCorrupt, .replaceSanitized: try await replaceBlockedWarning(scenario)
        case .replaceUnsafePath: try await replaceUnsafePath()
        }
    }

    private func replaceBlockedWarning(_ scenario: ExplicitReplacementCase) async throws {
        let sanitized = scenario == .replaceSanitized
        try await Self.withTemporarySupportDirectoryAsync { tempDir in
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try Self.write(Self.snapshot(groupName: sanitized ? "ops\u{202E}" : "original"), to: tempDir)
            let result = SessionPersistence.load(afterSnapshotOpen: {
                try FileManager.default.removeItem(at: snapshotURL)
                try Data("replacement".utf8).write(to: snapshotURL, options: .atomic)
            })
            let warning = try #require(result.recoveryWarning)
            #expect(!SessionPersistence.canAcknowledgeRecoveryWarning(warning))
            let store = SessionStore(restoring: Self.snapshot(groupName: "approved"))
            try await SessionPersistence.replaceSnapshotAfterRecovery(
                with: store, warning: warning, generatedDocumentPrune: { _ in }
            ).get()
            #expect(SessionPersistence.activeRecoveryWarning == nil)
            #expect(try SessionSnapshot.decode(from: Data(contentsOf: snapshotURL)).groups.map(\.name) == ["approved"])
            try SessionPersistence.flush(store).get()
        }
    }

    private func replaceUnsafePath() async throws {
        try await Self.withTemporarySupportDirectoryAsync { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let snapshotURL = tempDir.appending(path: "session-state.json")
            let targetURL = tempDir.appending(path: "target.json")
            let targetData = Data("leave target alone".utf8)
            try targetData.write(to: targetURL)
            try FileManager.default.createSymbolicLink(
                at: snapshotURL,
                withDestinationURL: targetURL
            )

            let result = SessionPersistence.load()
            let warning = try #require(result.recoveryWarning)
            _ = SessionPersistence.flush(
                SessionStore(restoring: Self.snapshot(groupName: "blocked"))
            )
            #expect(try Data(contentsOf: targetURL) == targetData)
            #expect(((try? snapshotURL.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink) == true)

            try await SessionPersistence.replaceSnapshotAfterRecovery(
                with: SessionStore(restoring: Self.tabSnapshot(includesTerminalTab: true)),
                warning: warning
            )
            .get()

            let savedSnapshot = try SessionSnapshot.decode(from: Data(contentsOf: snapshotURL))
            #expect(savedSnapshot.schemaVersion == 8)
            #expect(savedSnapshot.groups.map(\.name) == ["replacement"])
            #expect(try Data(contentsOf: targetURL) == targetData)
        }
    }
}
