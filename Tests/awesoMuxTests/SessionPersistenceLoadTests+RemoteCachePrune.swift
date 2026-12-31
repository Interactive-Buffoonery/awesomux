@testable import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

enum RemoteCachePruneCase: String, CaseIterable {
    case pruneUnusedCache = "remoteMarkdownCachePrunesUnreferencedSnapshotsAfterSuccessfulLoad"
    case keepRecentlyClosedCache = "remoteMarkdownCacheKeepsRecentlyClosedSnapshots"
    case keepLiveCacheSlots = "remoteMarkdownCacheKeepsDisplayedAndSiblingSlotsForLiveIdentity"
    case preserveCacheOnRecovery = "corruptedSnapshotRecoveryLeavesRemoteMarkdownCacheUntouched"
    case rejectSymlinkedRoot = "remoteMarkdownCachePruningRefusesSymlinkedCacheRoot"
    case pruneUsingLiveStore = "recoveryReplacementPrunesAgainstLiveStore"
}

extension SessionPersistenceDomainTests.SessionPersistenceLoadTests {
    @Test(arguments: RemoteCachePruneCase.allCases)
    func remoteCachePrune(_ scenario: RemoteCachePruneCase) async throws {
        switch scenario {
        case .pruneUnusedCache: try pruneUnusedCache()
        case .keepRecentlyClosedCache: try keepRecentlyClosedCache()
        case .keepLiveCacheSlots: try await keepLiveCacheSlots()
        case .preserveCacheOnRecovery: try preserveCacheOnRecovery()
        case .rejectSymlinkedRoot: try await rejectSymlinkedRoot()
        case .pruneUsingLiveStore: try await pruneUsingLiveStore()
        }
    }

    private func pruneUnusedCache() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let cacheDir = tempDir.appending(path: "remote-markdown", directoryHint: .isDirectory)
            // 0o700, because that is the only mode production ever creates this
            // at: the cache is made through `validatedOwnerOnlyDirectory`, and
            // the read-only prune path refuses a directory left wider.
            try FileManager.default.createDirectory(
                at: cacheDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let identity = ResourceIdentity(
                location: .remote(RemoteTarget(parsing: "devbox")!),
                path: ResourcePath(rawValue: "/repo/kept.md")
            )
            let fetcher = RemoteMarkdownSnapshotFetcher(cacheDirectoryURL: cacheDir)
            let kept = try #require(
                fetcher.snapshotFileURLs(for: identity)?.first {
                    !RemoteMarkdownSnapshotFetcher.isFailureDocumentPath($0)
                }
            )
            let orphan = cacheDir.appending(path: "orphan.md")
            try Data("kept".utf8).write(to: kept)
            try Data("orphan".utf8).write(to: orphan)

            let terminal = TerminalPane(title: "shell", workingDirectory: "~", executionPlan: .local)
            let doc = DocumentPane(
                fileURL: kept,
                title: "kept.md",
                remoteResourceIdentity: identity
            )
            let session = TerminalSession(
                title: "shell",
                workingDirectory: "~",
                layout: .split(
                    TerminalSplit(
                        orientation: .vertical,
                        first: .pane(terminal),
                        second: .documentGroup(DocumentGroup(tabs: [doc], selectedTabID: doc.id))
                    )),
                activePaneID: terminal.id
            )
            try Self.write(
                SessionSnapshot(
                    groups: [SessionGroup(name: "ops", sessions: [session])],
                    selectedSessionID: session.id
                ),
                to: tempDir
            )

            let result = SessionPersistence.load()
            SessionPersistence.pruneGeneratedDocumentsForTesting(keeping: result.store)

            #expect(result.recoveryWarning == nil)
            #expect(FileManager.default.fileExists(atPath: kept.path))
            #expect(!FileManager.default.fileExists(atPath: orphan.path))
        }
    }

    private func keepRecentlyClosedCache() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let cacheDir = tempDir.appending(path: "remote-markdown", directoryHint: .isDirectory)
            // 0o700, because that is the only mode production ever creates this
            // at: the cache is made through `validatedOwnerOnlyDirectory`, and
            // the read-only prune path refuses a directory left wider.
            try FileManager.default.createDirectory(
                at: cacheDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let identity = ResourceIdentity(
                location: .remote(RemoteTarget(parsing: "devbox")!),
                path: ResourcePath(rawValue: "/repo/recent.md")
            )
            let fetcher = RemoteMarkdownSnapshotFetcher(cacheDirectoryURL: cacheDir)
            let kept = try #require(
                fetcher.snapshotFileURLs(for: identity)?.first {
                    !RemoteMarkdownSnapshotFetcher.isFailureDocumentPath($0)
                }
            )
            let orphan = cacheDir.appending(path: "orphan.md")
            try Data("recent".utf8).write(to: kept)
            try Data("orphan".utf8).write(to: orphan)

            let store = recentDocumentStore(kept, identity: identity)

            SessionPersistence.pruneGeneratedDocumentsForTesting(keeping: store)

            #expect(FileManager.default.fileExists(atPath: kept.path))
            #expect(!FileManager.default.fileExists(atPath: orphan.path))
        }
    }

    private func keepLiveCacheSlots() async throws {
        try await Self.withTemporarySupportDirectoryAsync { tempDir in
            let cacheDir = tempDir.appending(path: "remote-markdown", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: cacheDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let identity = ResourceIdentity(
                location: .remote(RemoteTarget(parsing: "devbox")!),
                path: ResourcePath(rawValue: "/repo/README.md")
            )
            let fetcher = RemoteMarkdownSnapshotFetcher(cacheDirectoryURL: cacheDir)
            let siblingURLs = try #require(fetcher.snapshotFileURLs(for: identity))
            let failureURL = try #require(
                siblingURLs.first(where: RemoteMarkdownSnapshotFetcher.isFailureDocumentPath)
            )
            let cacheURL = try #require(
                siblingURLs.first { !RemoteMarkdownSnapshotFetcher.isFailureDocumentPath($0) }
            )
            let legacyDisplayedURL = cacheDir.appending(path: "legacy-display.md")
            let orphan = cacheDir.appending(path: "orphan.md")
            for url in [failureURL, cacheURL, legacyDisplayedURL, orphan] {
                try Data(url.lastPathComponent.utf8).write(to: url)
            }

            let store = liveDocumentStore(legacyDisplayedURL, identity: identity)
            let references = SessionPersistence.generatedDocumentReferences(
                keeping: store,
                remoteMarkdown: fetcher
            )

            fetcher.pruneUnreferencedSnapshotsImmediately(
                keeping: references.remoteMarkdownSnapshots
            )

            #expect(FileManager.default.fileExists(atPath: failureURL.path))
            #expect(FileManager.default.fileExists(atPath: cacheURL.path))
            #expect(FileManager.default.fileExists(atPath: legacyDisplayedURL.path))
            #expect(!FileManager.default.fileExists(atPath: orphan.path))

            let failedRefresh = RemoteMarkdownSnapshotFetcher(
                cacheDirectoryURL: cacheDir,
                fetchOverride: { _ in .nonZeroExit(255) }
            )
            let reference = try #require(RemoteMarkdownReference.make(identity: identity))
            guard case .cached(let snapshot, _) = await failedRefresh.fetch(reference) else {
                Issue.record("expected the retained cache slot after a failed refresh")
                return
            }
            #expect(snapshot.fileURL == cacheURL)
        }
    }

    private func preserveCacheOnRecovery() throws {
        try Self.withTemporarySupportDirectory { tempDir in
            let cacheDir = tempDir.appending(path: "remote-markdown", directoryHint: .isDirectory)
            // 0o700, because that is the only mode production ever creates this
            // at: the cache is made through `validatedOwnerOnlyDirectory`, and
            // the read-only prune path refuses a directory left wider.
            try FileManager.default.createDirectory(
                at: cacheDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let cached = cacheDir.appending(path: "kept-for-archive.md")
            try Data("cached".utf8).write(to: cached)
            let snapshotURL = tempDir.appending(path: "session-state.json")
            try Data("{not-json".utf8).write(to: snapshotURL)

            let result = SessionPersistence.load()

            guard case .archivedSnapshot = result.recoveryWarning?.kind else {
                Issue.record("expected archived snapshot warning")
                return
            }
            #expect(FileManager.default.fileExists(atPath: cached.path))
        }
    }

    private func rejectSymlinkedRoot() async throws {
        try await Self.withTemporarySupportDirectoryAsync { tempDir in
            let targetDir = tempDir.appending(path: "target", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            let victim = targetDir.appending(path: "victim.md")
            try Data("do not delete".utf8).write(to: victim)
            let cacheDir = tempDir.appending(path: "remote-markdown", directoryHint: .isDirectory)
            try FileManager.default.createSymbolicLink(at: cacheDir, withDestinationURL: targetDir)

            await RemoteMarkdownSnapshotFetcher(cacheDirectoryURL: cacheDir)
                .pruneUnreferencedSnapshots(keeping: [])

            #expect(FileManager.default.fileExists(atPath: victim.path))
        }
    }

    private func pruneUsingLiveStore() async throws {
        try await Self.withTemporarySupportDirectoryAsync { tempDir in
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            try Data("{not-json".utf8).write(
                to: tempDir.appending(path: "session-state.json")
            )
            let loadResult = SessionPersistence.load()
            let warning = try #require(loadResult.recoveryWarning)
            let replacementStore = SessionStore(
                restoring: Self.snapshot(groupName: "durable")
            )
            var prunedGroupNames: [String] = []

            try await SessionPersistence.replaceSnapshotAfterRecovery(
                with: replacementStore,
                warning: warning,
                afterSnapshotCapture: {
                    replacementStore.addSession(groupName: "newer mutation")
                },
                generatedDocumentPrune: { liveStore in
                    prunedGroupNames = liveStore.groups.map(\.name)
                }
            )
            .get()

            #expect(prunedGroupNames == ["durable", "newer mutation"])
        }
    }

    private func recentDocumentStore(_ kept: URL, identity: ResourceIdentity) -> SessionStore {
        let terminal = TerminalPane(title: "shell", workingDirectory: "~", executionPlan: .local)
        let doc = DocumentPane(
            fileURL: kept,
            title: "recent.md",
            remoteResourceIdentity: identity
        )
        let layout = TerminalPaneLayout.split(
            TerminalSplit(
                orientation: .vertical,
                first: .pane(terminal),
                second: .documentGroup(DocumentGroup(tabs: [doc], selectedTabID: doc.id))
            ))
        let recent = RecentlyClosedWorkspace(
            sessionID: UUID(),
            title: "remote docs",
            isTitleUserEdited: false,
            agentKind: .shell,
            layout: layout,
            activePaneID: terminal.id,
            groupID: UUID(),
            groupName: "ops",
            groupRemote: nil,
            indexInGroup: 0,
            closedAt: Date()
        )
        return SessionStore(
            restoring: SessionSnapshot(
                groups: [SessionGroup(name: "ops", sessions: [])],
                selectedSessionID: nil,
                recentlyClosed: [recent]
            ))
    }

    private func liveDocumentStore(_ legacyDisplayedURL: URL, identity: ResourceIdentity) -> SessionStore {
        let terminal = TerminalPane(title: "shell", workingDirectory: "~", executionPlan: .local)
        let doc = DocumentPane(
            fileURL: legacyDisplayedURL,
            title: "README.md",
            remoteResourceIdentity: identity
        )
        let session = TerminalSession(
            title: "shell",
            workingDirectory: "~",
            layout: .split(
                TerminalSplit(
                    orientation: .vertical,
                    first: .pane(terminal),
                    second: .documentGroup(DocumentGroup(tabs: [doc], selectedTabID: doc.id))
                )),
            activePaneID: terminal.id
        )
        return SessionStore(
            restoring: SessionSnapshot(
                groups: [SessionGroup(name: "ops", sessions: [session])],
                selectedSessionID: session.id
            )
        )
    }
}
