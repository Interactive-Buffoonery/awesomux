import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

extension BranchChangesOpenerTests {
    // MARK: - Diff outcomes

    @Test("a truncated diff is rendered and marked incomplete")
    func truncationPropagatesToTheDocument() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        let runner = SpyGitRunner(responses: [
            .refs: [Self.refListing([("refs/remotes/origin/main", "")])], .diff: [.outputTruncated(Data("+partial\n".utf8))],
        ])
        let cacheDirectory = repository.cacheDirectory
        let result = await opener(runner, cacheDirectory: cacheDirectory).open(
            session: session(workingDirectory: repository.root.path)
        )
        let opened = try #require(result.success)
        let source = try #require(opened.source)
        #expect(try String(contentsOf: opened.fileURL, encoding: .utf8) == source)
        guard case let .native(snapshot) = LocalBranchChangesSnapshot.read(source) else {
            Issue.record("Expected a native branch comparison")
            return
        }
        #expect(snapshot.patch.isTruncated)
    }

    // MARK: - TOCTOU bookend

    @Test("a detached HEAD bookends against HEAD, not against a branch name")
    func detachedHeadBookend() async throws {
        let repository = try ValidatedRepository(
            head: "3f0c2c9b1d0a7e5b4c3d2e1f00112233445566aa\n"
        )
        defer { repository.remove() }
        let cacheDirectory = repository.cacheDirectory
        let runner = SpyGitRunner(responses: [
            .refs: [Self.refListing([("refs/remotes/origin/main", "")])], .diff: [.success(Data("+diff\n".utf8))],
        ])
        let result = await opener(runner, cacheDirectory: cacheDirectory).open(
            session: session(workingDirectory: repository.root.path)
        )
        let opened = try #require(result.success)
        #expect(opened.identity.gitBranch == nil)
        #expect(opened.identity.displayBranch == "HEAD")
    }

    // MARK: - Cache slots

    @Test("re-running against the same branch replaces the same file")
    func rerunReusesTheSameSlot() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        let cacheDirectory = repository.cacheDirectory
        func run(_ diff: String) async throws -> OpenedBranchChanges {
            let runner = SpyGitRunner(responses: [
                .refs: [Self.refListing([("refs/remotes/origin/main", "")])], .diff: [.success(Data(diff.utf8))],
            ])
            let result = await opener(runner, cacheDirectory: cacheDirectory).open(
                session: session(workingDirectory: repository.root.path)
            )
            return try #require(result.success)
        }
        let first = try await run("+first\n")
        let second = try await run("+second\n")
        #expect(first.fileURL == second.fileURL)
        let source = try String(contentsOf: second.fileURL, encoding: .utf8)
        #expect(source == second.source)
        #expect(source != first.source)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path).count == 1)
    }

    @MainActor
    @Test("a superseded invocation leaves the shared slot to the newer one")
    func supersededInvocationWritesNothing() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        let cacheDirectory = repository.cacheDirectory
        // Two different panes, one repository, one branch, one base ref — so one
        // cache slot. Tickets are issued in press order, on the main actor.
        let coordinator = BranchChangesCoordinator()
        let stale = coordinator.begin(paneID: UUID())
        let current = coordinator.begin(paneID: UUID())

        func run(_ diff: String, ticket: Int) async
            -> Result<OpenedBranchChanges, BranchChangesFailure>
        {
            let runner = SpyGitRunner(responses: [
                .refs: [Self.refListing([("refs/remotes/origin/main", "")])], .diff: [.success(Data(diff.utf8))],
            ])
            return await opener(runner, cacheDirectory: cacheDirectory).open(
                session: session(workingDirectory: repository.root.path),
                claimingSlot: { coordinator.claimSlot($0, ticket: ticket) }
            )
        }

        // The newer invocation finishes FIRST. That is the ordering a per-pane
        // gate cannot survive: it would discard neither result, and the older
        // run's bytes would land on disk under the newer run's open tab.
        let winner = try #require((await run("+current\n", ticket: current)).success)
        let loser = await run("+stale\n", ticket: stale)

        let shared = try #require(loser.success)
        #expect(shared.fileURL == winner.fileURL)
        #expect(shared.source == nil)
        let onDisk = try String(contentsOf: winner.fileURL, encoding: .utf8)
        let winnerSource = try #require(winner.source)
        #expect(onDisk == winnerSource)
        #expect(try FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path).count == 1)
    }

    enum SlotIdentityCase: String, CaseIterable {
        case longSharedPrefixesGetDistinctSlots
        case slotKeyIsLengthPrefixed
        case detachedSlotMarkerIsNotAValidRefname
    }

    @Test(arguments: SlotIdentityCase.allCases)
    func slotIdentity(_ scenario: SlotIdentityCase) {
        switch scenario {
        case .longSharedPrefixesGetDistinctSlots:
            let prefix = String(repeating: "release/2026-08-", count: 4)
            let first = BranchChangesOpener.cacheIdentityKey(
                validatedRepoRootPath: "/repo", gitBranch: prefix + "a", baseRef: "refs/heads/main")
            let second = BranchChangesOpener.cacheIdentityKey(
                validatedRepoRootPath: "/repo", gitBranch: prefix + "b", baseRef: "refs/heads/main")
            #expect(first != second)
        case .slotKeyIsLengthPrefixed:
            #expect(
                BranchChangesOpener.cacheIdentityKey(
                    validatedRepoRootPath: "/a", gitBranch: "b", baseRef: "c")
                    != BranchChangesOpener.cacheIdentityKey(
                        validatedRepoRootPath: "/a", gitBranch: "", baseRef: "bc")
            )
        case .detachedSlotMarkerIsNotAValidRefname:
            // A leading space is illegal in a refname, so nothing git can produce
            // equals the marker.
            #expect(BranchChangesOpener.detachedSlotMarker.hasPrefix(" "))
            #expect(
                BranchChangesOpener.cacheIdentityKey(
                    validatedRepoRootPath: "/a", gitBranch: nil, baseRef: "c")
                    != BranchChangesOpener.cacheIdentityKey(
                        validatedRepoRootPath: "/a", gitBranch: "HEAD", baseRef: "c")
            )
        }
    }

    // MARK: - Prune keep-set

    @MainActor
    @Test("the keep-set retains a branch diff by identity OR by directory membership")
    func keepSetUnionsIdentityAndDirectoryMembership() throws {
        let temporary = try TemporaryDirectory(prefix: "awesomux-branch-changes")
        defer { withExtendedLifetime(temporary) {} }
        let cacheDirectory = temporary.url.appending(
            path: BranchChangesOpener.cacheDirectoryName,
            directoryHint: .isDirectory
        )
        // In the cache directory but with no identity — the case a tolerant
        // decode produces.
        let byDirectory = cacheDirectory.appending(path: "one.branch-changes.md")
        // Carries an identity but sits somewhere the store no longer recognizes
        // — a moved Application Support, or a cache that failed validation.
        let byIdentity = temporary.url.appending(path: "stranded.branch-changes.md")
        // A user's own file that happens to carry the suffix is not ours.
        let userFile = temporary.url.appending(path: "notes.branch-changes.md")

        let store = try referenceStore(byDirectory: byDirectory, byIdentity: byIdentity, userFile: userFile)

        let references = SessionPersistence.generatedDocumentReferences(
            keeping: store,
            branchChanges: BranchChangesOpener(
                cache: GeneratedDocumentCache(
                    cacheDirectoryURL: cacheDirectory,
                    fileNameSuffix: BranchChangesOpener.fileNameSuffix
                )
            )
        )
        #expect(references.branchChanges == [byDirectory, byIdentity])
        #expect(!references.branchChanges.contains(userFile))
        #expect(references.agentTranscripts.isEmpty)
    }

    @MainActor private func referenceStore(byDirectory: URL, byIdentity: URL, userFile: URL) throws -> SessionStore {
        let identity = try #require(
            BranchChangesIdentity(
                gitBranch: "feature/x",
                baseRef: "refs/remotes/origin/main",
                repositoryName: "awesomux"
            ))
        let terminal = TerminalPane(title: "shell", workingDirectory: "~", executionPlan: .local)
        let tabs = [
            DocumentPane(fileURL: byDirectory, title: "one"),
            DocumentPane(fileURL: byIdentity, title: "two", branchChangesIdentity: identity),
            DocumentPane(fileURL: userFile, title: "notes"),
        ]
        let workspace = TerminalSession(
            title: "shell",
            workingDirectory: "~",
            layout: .split(
                TerminalSplit(
                    orientation: .vertical,
                    first: .pane(terminal),
                    second: .documentGroup(DocumentGroup(tabs: tabs, selectedTabID: tabs[0].id))
                )
            ),
            activePaneID: terminal.id
        )
        return SessionStore(
            restoring: SessionSnapshot(
                groups: [SessionGroup(name: "ops", sessions: [workspace])],
                selectedSessionID: workspace.id
            )
        )
    }
}
