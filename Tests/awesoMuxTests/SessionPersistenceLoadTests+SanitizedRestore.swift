@testable import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

enum SanitizedRestoreCase: String, CaseIterable {
    case archiveBeforeCleanedSave = "sanitizedRestoreCopiesOriginalSnapshotBeforeCleanedSave"
    case recoverMixedV6 = "genuineV6MixedSnapshotRecoversThroughFullLoadPipeline"
}

extension SessionPersistenceDomainTests.SessionPersistenceLoadTests {
    @Test(arguments: SanitizedRestoreCase.allCases)
    func sanitizedRestore(_ scenario: SanitizedRestoreCase) throws {
        switch scenario {
        case .archiveBeforeCleanedSave: try archiveBeforeCleanedSave()
        case .recoverMixedV6: try recoverMixedV6()
        }
    }

    private func archiveBeforeCleanedSave() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let snapshot = Self.snapshot(groupName: "ops\u{202E}")
            let originalData = try Self.write(snapshot, to: tempDir)

            let result = SessionPersistence.load()

            guard case let .sanitizedRestore(summary, archivedSnapshotURL, archiveError) = result.recoveryWarning?.kind else {
                Issue.record("expected sanitized restore warning")
                return
            }
            #expect(summary.groupNameAdjustments == 1)
            #expect(result.store.groups.first?.name == "ops")
            let archiveURL = try #require(archivedSnapshotURL)
            #expect(archiveError == nil)
            #expect(FileManager.default.fileExists(atPath: archiveURL.path))
            #expect(try Data(contentsOf: archiveURL) == originalData)
            #expect(archiveURL.deletingLastPathComponent() == tempDir)
            #expect(archiveURL.lastPathComponent.contains("session-state.sanitized-"))
            // The archive can mirror sensitive cwds, so it must be private.
            let permissions =
                try FileManager.default
                .attributesOfItem(atPath: archiveURL.path)[.posixPermissions] as? NSNumber
            #expect(permissions?.int16Value == 0o600)
        }
    }

    private func recoverMixedV6() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let cacheDir = tempDir.appending(path: "remote-markdown", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: cacheDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let legacyDisplayedURL = cacheDir.appending(path: "legacy-origin-hash.md")
            let orphanURL = cacheDir.appending(path: "orphan.md")
            try Data("# Legacy snapshot".utf8).write(to: legacyDisplayedURL)
            try Data("orphan".utf8).write(to: orphanURL)
            let fixture = try String(contentsOf: Self.v6MixedSnapshotFixtureURL, encoding: .utf8)
            let encodedLegacyURL = legacyDisplayedURL.absoluteString.replacingOccurrences(
                of: "/",
                with: "\\/"
            )
            let fixtureData = Data(
                fixture.replacingOccurrences(
                    of: "file:\\/\\/\\/tmp\\/awesomux-v6-cache\\/remote.md",
                    with: encodedLegacyURL
                ).utf8
            )
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            try fixtureData.write(to: tempDir.appending(path: "session-state.json"))

            let result = SessionPersistence.load()

            guard
                case let .sanitizedRestore(summary, archiveURL, archiveError) =
                    result.recoveryWarning?.kind
            else {
                Issue.record("expected a visible sanitized-restore warning")
                return
            }
            #expect(summary.droppedDocumentTabs == 2)
            #expect(archiveError == nil)
            #expect(try Data(contentsOf: #require(archiveURL)) == fixtureData)
            #expect(try Self.sanitizedArchives(in: tempDir).count == 1)
            #expect(try Self.corruptedArchives(in: tempDir).isEmpty)
            #expect(result.store.groups.map(\.name) == ["mixed", "fallback"])
            #expect(result.store.selectedSessionID == UUID(uuidString: "40000000-0000-0000-0000-000000000001"))

            try verifyMixedSession(result.store, cacheDir: cacheDir, legacyDisplayedURL: legacyDisplayedURL, orphanURL: orphanURL)
        }
    }

    private func verifyMixedSession(_ store: SessionStore, cacheDir: URL, legacyDisplayedURL: URL, orphanURL: URL) throws {
        let mixedSession = try #require(store.groups.first?.sessions.first)
        guard case let .split(split) = mixedSession.layout,
            case let .documentGroup(documentGroup) = split.second
        else {
            Issue.record("expected the healthy mixed document group to survive")
            return
        }
        #expect(
            documentGroup.tabs.map(\.id) == [
                UUID(uuidString: "20000000-0000-0000-0000-000000000001"),
                UUID(uuidString: "20000000-0000-0000-0000-000000000002"),
            ])
        #expect(documentGroup.selectedTabID == UUID(uuidString: "20000000-0000-0000-0000-000000000001"))
        let remoteDocument = try #require(documentGroup.tabs.last)
        #expect(remoteDocument.remoteResourceIdentity?.remoteTarget?.sshDestination == "devbox")
        #expect(remoteDocument.remoteResourceIdentity?.path.rawValue == "/repo/generated:/README.md")
        #expect(remoteDocument.fileURL == legacyDisplayedURL)

        let fetcher = RemoteMarkdownSnapshotFetcher(cacheDirectoryURL: cacheDir)
        let migratedIdentity = try #require(remoteDocument.remoteResourceIdentity)
        let canonicalURLs = try #require(
            fetcher.snapshotFileURLs(for: migratedIdentity)
        )
        #expect(!canonicalURLs.contains(legacyDisplayedURL))
        let references = SessionPersistence.generatedDocumentReferences(
            keeping: store,
            remoteMarkdown: fetcher
        )
        #expect(references.remoteMarkdownSnapshots.isSuperset(of: canonicalURLs))
        #expect(references.remoteMarkdownSnapshots.contains(legacyDisplayedURL))
        fetcher.pruneUnreferencedSnapshotsImmediately(
            keeping: references.remoteMarkdownSnapshots
        )
        #expect(FileManager.default.fileExists(atPath: legacyDisplayedURL.path))
        #expect(!FileManager.default.fileExists(atPath: orphanURL.path))

        let fallbackSession = try #require(store.groups.last?.sessions.first)
        guard case let .pane(fallbackPane) = fallbackSession.layout else {
            Issue.record("expected an empty recovered document leaf to collapse to its terminal sibling")
            return
        }
        #expect(fallbackPane.id == UUID(uuidString: "10000000-0000-0000-0000-000000000002"))
    }
}
