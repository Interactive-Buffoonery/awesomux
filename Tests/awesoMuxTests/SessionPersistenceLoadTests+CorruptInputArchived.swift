@testable import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

enum CorruptInputArchivedCase: String, CaseIterable {
    case snapshotMissingGroupsKeyIsQuarantined
    case futureSchemaVersionIsQuarantined
    case preserveBytesAndProtectPath = "corruptedSnapshotArchivesExactBytesAndKeepsLivePathProtected"
    case archiveMalformedRemote = "malformedRemoteMetadataArchivesInsteadOfBecomingLocalGroup"
    case zeroByteSnapshotIsQuarantined
    case nestingDepthScanCountsAndSkipsStrings
    case deeplyNestedLayoutIsQuarantined
}

extension SessionPersistenceDomainTests.SessionPersistenceLoadTests {
    @Test(arguments: CorruptInputArchivedCase.allCases)
    func corruptInputArchived(_ scenario: CorruptInputArchivedCase) throws {
        switch scenario {
        case .snapshotMissingGroupsKeyIsQuarantined: try snapshotMissingGroupsKeyIsQuarantined()
        case .futureSchemaVersionIsQuarantined: try futureSchemaVersionIsQuarantined()
        case .preserveBytesAndProtectPath: try preserveBytesAndProtectPath()
        case .archiveMalformedRemote: try archiveMalformedRemote()
        case .zeroByteSnapshotIsQuarantined: try zeroByteSnapshotIsQuarantined()
        case .nestingDepthScanCountsAndSkipsStrings: try nestingDepthScanCountsAndSkipsStrings()
        case .deeplyNestedLayoutIsQuarantined: try deeplyNestedLayoutIsQuarantined()
        }
    }

    private func snapshotMissingGroupsKeyIsQuarantined() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try Data(#"{"schemaVersion":4}"#.utf8).write(to: snapshotURL)

            let result = SessionPersistence.load()

            guard case let .archivedSnapshot(archivedSnapshotURL, archiveError) = result.recoveryWarning?.kind else {
                Issue.record("expected archived snapshot warning for missing groups key")
                return
            }
            let archiveURL = try #require(archivedSnapshotURL)
            #expect(archiveError == nil)
            #expect(archiveURL.lastPathComponent.contains("session-state.corrupted-"))
            #expect(FileManager.default.fileExists(atPath: archiveURL.path))
            #expect(FileManager.default.fileExists(atPath: snapshotURL.path))
        }
    }

    private func futureSchemaVersionIsQuarantined() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let snapshotURL = tempDir.appending(path: "session-state.json")
            let futureData = Data(
                #"{"schemaVersion":\#(SessionSnapshot.currentSchemaVersion + 1),"groups":[]}"#.utf8
            )
            try futureData.write(to: snapshotURL)

            let result = SessionPersistence.load()

            guard case let .archivedSnapshot(archivedSnapshotURL, archiveError) = result.recoveryWarning?.kind else {
                Issue.record("expected archived snapshot warning for a future schema version")
                return
            }
            let archiveURL = try #require(archivedSnapshotURL)
            #expect(archiveError == nil)
            #expect(try Data(contentsOf: archiveURL) == futureData)
            #expect(try Data(contentsOf: snapshotURL) == futureData)
        }
    }

    private func preserveBytesAndProtectPath() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let snapshotURL = tempDir.appending(path: "session-state.json")
            let corruptedData = Data("{not-json".utf8)
            try corruptedData.write(to: snapshotURL)

            let result = SessionPersistence.load()

            guard case let .archivedSnapshot(archivedSnapshotURL, archiveError) = result.recoveryWarning?.kind else {
                Issue.record("expected archived snapshot warning")
                return
            }
            let archiveURL = try #require(archivedSnapshotURL)
            #expect(archiveError == nil)
            #expect(archiveURL.lastPathComponent.contains("session-state.corrupted-"))
            #expect(FileManager.default.fileExists(atPath: archiveURL.path))
            #expect(try Data(contentsOf: archiveURL) == corruptedData)
            #expect(try Data(contentsOf: snapshotURL) == corruptedData)
        }
    }

    private func archiveMalformedRemote() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let groupID = UUID()
            let json = """
                {
                  "schemaVersion": \(SessionSnapshot.currentSchemaVersion),
                  "groups": [
                    {
                      "id": "\(groupID.uuidString)",
                      "name": "remote",
                      "remote": { "user": "ed" },
                      "sessions": []
                    }
                  ],
                  "selectedSessionID": null
                }
                """
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            try Data(json.utf8).write(to: tempDir.appending(path: "session-state.json"))

            let result = SessionPersistence.load()

            guard case let .archivedSnapshot(archivedSnapshotURL, archiveError) = result.recoveryWarning?.kind else {
                Issue.record("expected malformed remote metadata to be archived")
                return
            }
            #expect(archiveError == nil)
            #expect(archivedSnapshotURL != nil)
            #expect(result.store.groups.isEmpty)
        }
    }

    private func zeroByteSnapshotIsQuarantined() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try Data().write(to: snapshotURL)

            let result = SessionPersistence.load()

            guard case let .archivedSnapshot(archivedSnapshotURL, archiveError) = result.recoveryWarning?.kind else {
                Issue.record("expected archived snapshot warning for zero-byte snapshot")
                return
            }
            let archiveURL = try #require(archivedSnapshotURL)
            #expect(archiveError == nil)
            #expect(archiveURL.lastPathComponent.contains("session-state.corrupted-"))
            #expect(FileManager.default.fileExists(atPath: archiveURL.path))
            #expect((try Data(contentsOf: archiveURL)).isEmpty)
            #expect(FileManager.default.fileExists(atPath: snapshotURL.path))
        }
    }

    private func nestingDepthScanCountsAndSkipsStrings() throws {
        #expect(SessionPersistence.maxJSONNestingDepth(in: Data("{}".utf8)) == 1)
        #expect(SessionPersistence.maxJSONNestingDepth(in: Data("[[[]]]".utf8)) == 3)
        #expect(SessionPersistence.maxJSONNestingDepth(in: Data("{\"a\":[{\"b\":1}]}".utf8)) == 3)
        // Braces inside a string value must NOT inflate the depth, even escaped
        // quotes — a working directory like "~/a{b" is legitimate.
        #expect(SessionPersistence.maxJSONNestingDepth(in: Data("{\"t\":\"{{{[[[\"}".utf8)) == 1)
        #expect(SessionPersistence.maxJSONNestingDepth(in: Data("{\"t\":\"a\\\"{b\"}".utf8)) == 1)

        let deep = String(repeating: "[", count: 600) + String(repeating: "]", count: 600)
        #expect(SessionPersistence.maxJSONNestingDepth(in: Data(deep.utf8)) == 600)
        #expect(600 > SessionPersistence.maxSnapshotNestingDepth)
    }

    private func deeplyNestedLayoutIsQuarantined() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            // A valid snapshot wrapper whose layout is a 1,000-deep `split`
            // chain — far past the recursion depth that overflows the stack.
            // Built as a string so encoding it doesn't itself recurse/overflow.
            let snapshotURL = tempDir.appending(path: "session-state.json")
            let json = Self.deeplyNestedSnapshotJSON(depth: 1000)
            let data = Data(json.utf8)
            // The depth guard — not the recursive decode — is what must fire here.
            #expect(
                SessionPersistence.maxJSONNestingDepth(in: data)
                    > SessionPersistence.maxSnapshotNestingDepth
            )
            try data.write(to: snapshotURL)

            // Must return (not crash) with a quarantine warning.
            let result = SessionPersistence.load()

            guard case let .archivedSnapshot(archivedSnapshotURL, archiveError) = result.recoveryWarning?.kind else {
                Issue.record("expected archived snapshot warning for over-deep layout")
                return
            }
            #expect(archiveError == nil)
            #expect(archivedSnapshotURL?.lastPathComponent.contains("session-state.corrupted-") == true)
            #expect(try Data(contentsOf: snapshotURL) == data)
        }
    }
}
