import AwesoMuxBridgeProtocol
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import AwesoMuxCore
@testable import awesoMux

extension SessionPersistenceDomainTests.AgentTranscriptStoreTests {
    // MARK: - Pruning

    @Test(arguments: PruneAuthoredAndForeignFilesCase.allCases)
    func pruneAuthoredAndForeignFiles(_ scenario: PruneAuthoredAndForeignFilesCase) throws {
        switch scenario {
        case .pruneKeepsPostCaptureTranscript:
            try Self.withCacheDirectory { store, _ in
                // The scheduled prune's keep-set is captured before the render
                // lands (an empty set stands in for "captured before this write
                // existed"), and the cache lock alone cannot refresh it: the prune
                // could enumerate after the write and delete the file from under
                // the freshly opened tab. The store's authored set must keep it.
                let fileURL = try #require(
                    store.write("# transcript", agentKind: .claudeCode, sessionID: Self.sessionID)
                )

                store.pruneUnreferencedImmediately(keeping: [])

                #expect(FileManager.default.fileExists(atPath: fileURL.path))
                #expect(try String(contentsOf: fileURL, encoding: .utf8) == "# transcript")
            }
        case .pruneCollectsForeignFiles:
            try Self.withCacheDirectory { store, cacheDirectory in
                try FileManager.default.createOwnerOnlyDirectory(at: cacheDirectory)
                let written = try #require(
                    store.write("# transcript", agentKind: .claudeCode, sessionID: Self.sessionID)
                )
                // Planted out-of-band, so it has no authored-set protection: this
                // is the previous-launch orphan the keep-set alone must answer for.
                let orphan = cacheDirectory.appending(path: "orphan.transcript.md")
                try Data("transcript".utf8).write(to: orphan)

                store.pruneUnreferencedImmediately(keeping: [])

                #expect(FileManager.default.fileExists(atPath: written.path))
                #expect(!FileManager.default.fileExists(atPath: orphan.path))
            }
        }
    }

    @Test("prune keeps transcripts referenced by live and recently closed layouts")
    func pruneKeepsLiveAndRecentlyClosedReferences() throws {
        let temporaryDirectory = try TemporaryDirectory(prefix: "awesomux-agent-transcript")
        defer { withExtendedLifetime(temporaryDirectory) {} }
        let tempDir = temporaryDirectory.url

        try SessionPersistence.withTemporarySupportDirectory(tempDir) {
            let cacheDirectory = tempDir.appending(
                path: AgentTranscriptStore.directoryName,
                directoryHint: .isDirectory
            )
            // 0o700, matching the only mode production ever creates this at:
            // the read-only prune path refuses a directory left wider.
            try FileManager.default.createDirectory(
                at: cacheDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let live = cacheDirectory.appending(path: "live.transcript.md")
            let recent = cacheDirectory.appending(path: "recent.transcript.md")
            let orphan = cacheDirectory.appending(path: "orphan.transcript.md")
            for url in [live, recent, orphan] {
                try Data("transcript".utf8).write(to: url)
            }

            let store = pruningStore(live: live, recent: recent)

            SessionPersistence.pruneGeneratedDocumentsForTesting(keeping: store)

            #expect(FileManager.default.fileExists(atPath: live.path))
            // Reopening a recently-closed workspace restores this tab; pruning
            // against live groups alone would hand it a deleted file.
            #expect(FileManager.default.fileExists(atPath: recent.path))
            #expect(!FileManager.default.fileExists(atPath: orphan.path))
        }
    }

    private func pruningStore(live: URL, recent: URL) -> SessionStore {
        let liveTerminal = TerminalPane(
            title: "shell",
            workingDirectory: "~",
            executionPlan: .local
        )
        let liveSession = TerminalSession(
            title: "shell",
            workingDirectory: "~",
            layout: Self.layout(terminal: liveTerminal, documentURL: live),
            activePaneID: liveTerminal.id
        )
        let closedTerminal = TerminalPane(
            title: "shell",
            workingDirectory: "~",
            executionPlan: .local
        )
        let closed = RecentlyClosedWorkspace(
            sessionID: UUID(),
            title: "transcripts",
            isTitleUserEdited: false,
            agentKind: .shell,
            layout: Self.layout(terminal: closedTerminal, documentURL: recent),
            activePaneID: closedTerminal.id,
            groupID: UUID(),
            groupName: "ops",
            groupRemote: nil,
            indexInGroup: 0,
            closedAt: Date()
        )
        return SessionStore(
            restoring: SessionSnapshot(
                groups: [SessionGroup(name: "ops", sessions: [liveSession])],
                selectedSessionID: liveSession.id,
                recentlyClosed: [closed]
            )
        )
    }

}

enum PruneAuthoredAndForeignFilesCase: String, CaseIterable {
    case pruneKeepsPostCaptureTranscript = "pruneKeepsTranscriptWrittenAfterKeepSetCapture"
    case pruneCollectsForeignFiles
}
