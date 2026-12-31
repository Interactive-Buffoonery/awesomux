@testable import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

enum FileSwappedDuringLoadCase: String, CaseIterable {
    case warnOnArchiveFailure = "sanitizedRestoreArchiveCopyFailureStillWarns"
    case preserveSanitizedReplacement = "sanitizedRestoreLeavesRegularFileReplacementUntouched"
    case preserveQuarantineReplacement = "corruptedQuarantineLeavesPostValidationReplacementUntouched"
    case cleanLoadPathReplacementStaysProtected
}

extension SessionPersistenceDomainTests.SessionPersistenceLoadTests {
    @Test(arguments: FileSwappedDuringLoadCase.allCases)
    func fileSwappedDuringLoad(_ scenario: FileSwappedDuringLoadCase) async throws {
        switch scenario {
        case .warnOnArchiveFailure: try warnOnArchiveFailure()
        case .preserveSanitizedReplacement: try preserveSanitizedReplacement()
        case .preserveQuarantineReplacement: try preserveQuarantineReplacement()
        case .cleanLoadPathReplacementStaysProtected: try await cleanLoadPathReplacementStaysProtected()
        }
    }

    private func warnOnArchiveFailure() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try Self.write(Self.snapshot(groupName: "ops\u{202E}"), to: tempDir)
            let targetURL = tempDir.appending(path: "replacement-target.json")
            let targetData = Data("do not touch".utf8)
            try targetData.write(to: targetURL)

            let result = SessionPersistence.load(afterSnapshotOpen: {
                try FileManager.default.removeItem(at: snapshotURL)
                try FileManager.default.createSymbolicLink(
                    at: snapshotURL,
                    withDestinationURL: targetURL
                )
            })

            guard case let .sanitizedRestore(summary, archivedSnapshotURL, archiveError) = result.recoveryWarning?.kind else {
                Issue.record("expected sanitized restore warning")
                return
            }
            #expect(summary.groupNameAdjustments == 1)
            #expect(archivedSnapshotURL == nil)
            #expect(archiveError != nil)
            #expect(((try? snapshotURL.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink) == true)
            #expect(try Data(contentsOf: targetURL) == targetData)
        }
    }

    private func preserveSanitizedReplacement() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try Self.write(Self.snapshot(groupName: "ops\u{202E}"), to: tempDir)
            let replacementData = try JSONEncoder().encode(
                Self.snapshot(groupName: "replacement")
            )
            var didPruneRemoteMarkdown = false

            let result = SessionPersistence.load(
                afterSnapshotOpen: {
                    try FileManager.default.removeItem(at: snapshotURL)
                    try replacementData.write(to: snapshotURL)
                },
                generatedDocumentPrune: { _ in
                    didPruneRemoteMarkdown = true
                }
            )

            guard case let .sanitizedRestore(summary, archivedSnapshotURL, archiveError) = result.recoveryWarning?.kind else {
                Issue.record("expected sanitized restore warning")
                return
            }
            #expect(summary.groupNameAdjustments == 1)
            #expect(archivedSnapshotURL == nil)
            #expect(archiveError != nil)
            #expect(result.recoveryWarning?.preventsInitialSave == true)
            #expect(try Data(contentsOf: snapshotURL) == replacementData)
            #expect(!didPruneRemoteMarkdown)
        }
    }

    private func preserveQuarantineReplacement() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            let snapshotURL = tempDir.appending(path: "session-state.json")
            let corruptedData = Data("{not-json".utf8)
            try corruptedData.write(to: snapshotURL)
            let replacementData = try JSONEncoder().encode(
                Self.snapshot(groupName: "replacement")
            )

            let result = SessionPersistence.load(afterCorruptedSnapshotValidation: {
                try FileManager.default.removeItem(at: snapshotURL)
                try replacementData.write(to: snapshotURL)
            })

            guard case let .archivedSnapshot(archivedSnapshotURL, archiveError) = result.recoveryWarning?.kind else {
                Issue.record("expected archived snapshot warning")
                return
            }
            let archiveURL = try #require(archivedSnapshotURL)
            #expect(archiveError != nil)
            #expect(result.recoveryWarning?.preventsInitialSave == true)
            #expect(try Data(contentsOf: archiveURL) == corruptedData)
            #expect(try Data(contentsOf: snapshotURL) == replacementData)

            SessionPersistence.acknowledgeRecoveryWarning(
                try #require(result.recoveryWarning),
                thenSaving: nil
            )
            _ = SessionPersistence.flush(
                SessionStore(restoring: Self.snapshot(groupName: "must stay blocked"))
            )
            #expect(try Data(contentsOf: snapshotURL) == replacementData)
        }
    }

    private func cleanLoadPathReplacementStaysProtected() async throws {
        try await Self.withTemporarySupportDirectoryAsync { tempDir in
            let snapshotURL = tempDir.appending(path: "session-state.json")
            let replacementURL = tempDir.appending(path: "replacement.json")
            let files = try prepareReplacement(in: tempDir, replacementURL: replacementURL)

            let result = SessionPersistence.load(
                afterSnapshotOpen: {
                    try FileManager.default.removeItem(at: snapshotURL)
                    try FileManager.default.moveItem(at: replacementURL, to: snapshotURL)
                },
                generatedDocumentPrune: { store in
                    SessionPersistence.pruneGeneratedDocumentsForTesting(keeping: store)
                }
            )

            guard case let .snapshotConflict(archiveURL, archiveError) = result.recoveryWarning?.kind else {
                Issue.record("expected snapshot conflict warning")
                return
            }
            #expect(archiveError == nil)
            #expect(try Data(contentsOf: #require(archiveURL)) == files.openedData)
            #expect(result.store.groups.map(\.name) == ["opened"])
            result.store.addSession(groupName: "mutated")
            _ = SessionPersistence.flush(result.store)
            #expect(try Data(contentsOf: snapshotURL) == files.replacementData)
            #expect(FileManager.default.fileExists(atPath: files.openedCacheURL.path))
            #expect(FileManager.default.fileExists(atPath: files.replacementCacheURL.path))

            let replacementResult = await SessionPersistence.replaceSnapshotAfterRecovery(
                with: result.store,
                warning: try #require(result.recoveryWarning),
                generatedDocumentPrune: { store in
                    SessionPersistence.pruneGeneratedDocumentsForTesting(keeping: store)
                }
            )
            try replacementResult.get()

            #expect(FileManager.default.fileExists(atPath: files.openedCacheURL.path))
            #expect(!FileManager.default.fileExists(atPath: files.replacementCacheURL.path))
        }
    }

    private struct SwappedSnapshots {
        let openedData: Data
        let replacementData: Data
        let openedCacheURL: URL
        let replacementCacheURL: URL
    }

    private func prepareReplacement(in tempDir: URL, replacementURL: URL) throws -> SwappedSnapshots {
        let cacheDir = tempDir.appending(path: "remote-markdown", directoryHint: .isDirectory)
        // 0o700, because that is the only mode production ever creates this
        // at: the cache is made through `validatedOwnerOnlyDirectory`, and
        // the read-only prune path refuses a directory left wider.
        try FileManager.default.createDirectory(
            at: cacheDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fetcher = RemoteMarkdownSnapshotFetcher(cacheDirectoryURL: cacheDir)
        let openedIdentity = ResourceIdentity(
            location: .remote(RemoteTarget(parsing: "devbox")!),
            path: ResourcePath(rawValue: "/repo/opened.md")
        )
        let replacementIdentity = ResourceIdentity(
            location: .remote(RemoteTarget(parsing: "devbox")!),
            path: ResourcePath(rawValue: "/repo/replacement.md")
        )
        let openedCacheURL = try #require(
            fetcher.snapshotFileURLs(for: openedIdentity)?.first {
                !RemoteMarkdownSnapshotFetcher.isFailureDocumentPath($0)
            }
        )
        let replacementCacheURL = try #require(
            fetcher.snapshotFileURLs(for: replacementIdentity)?.first {
                !RemoteMarkdownSnapshotFetcher.isFailureDocumentPath($0)
            }
        )
        try Data("opened cache".utf8).write(to: openedCacheURL)
        try Data("replacement cache".utf8).write(to: replacementCacheURL)
        let openedData = try Self.write(
            Self.remoteSnapshot(
                groupName: "opened",
                cacheURL: openedCacheURL,
                remotePath: "/repo/opened.md"
            ),
            to: tempDir
        )
        let replacementData = try Self.write(
            Self.remoteSnapshot(
                groupName: "replacement",
                cacheURL: replacementCacheURL,
                remotePath: "/repo/replacement.md"
            ),
            to: tempDir,
            url: replacementURL
        )
        return SwappedSnapshots(
            openedData: openedData, replacementData: replacementData, openedCacheURL: openedCacheURL,
            replacementCacheURL: replacementCacheURL)
    }
}
