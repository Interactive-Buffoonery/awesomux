import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Testing

@testable import awesoMux

@Suite("Branch changes opener")
struct BranchChangesOpenerTests {

    // MARK: - Fixtures

    /// A repository whose `.git` passes `TerminalPathBarModel`'s admin-directory
    /// validation without a real `git init` — the opener's gate reads the
    /// filesystem, and the unit tests must not depend on a subprocess.
    private final class ValidatedRepository {
        let container: URL
        let root: URL
        var cacheDirectory: URL {
            container.appending(path: "cache", directoryHint: .isDirectory)
        }

        init(head: String = "ref: refs/heads/feature/x\n") throws {
            container = FileManager.default.temporaryDirectory
                .appending(
                    path: "awesomux-branch-changes-\(UUID().uuidString)",
                    directoryHint: .isDirectory
                )
            root = container.appending(path: "awesomux", directoryHint: .isDirectory)
            let git = root.appending(path: ".git", directoryHint: .isDirectory)
            for directory in ["objects", "refs"] {
                try FileManager.default.createDirectory(
                    at: git.appending(path: directory, directoryHint: .isDirectory),
                    withIntermediateDirectories: true
                )
            }
            try Data(head.utf8).write(to: git.appending(path: "HEAD"))
        }

        func remove() {
            try? FileManager.default.removeItem(at: container)
        }
    }

    private func session(workingDirectory: String, executionPlan: PaneExecutionPlan = .local)
        -> TerminalSession
    {
        let pane = TerminalPane(
            title: "zsh",
            workingDirectory: workingDirectory,
            executionPlan: executionPlan
        )
        var session = TerminalSession(
            title: "s",
            workingDirectory: workingDirectory,
            layout: .pane(pane)
        )
        session.activePaneID = pane.id
        return session
    }

    private func opener(_ runner: SpyGitRunner, cacheDirectory: URL) -> BranchChangesOpener {
        BranchChangesOpener(
            runner: runner,
            cache: GeneratedDocumentCache(
                cacheDirectoryURL: cacheDirectory,
                fileNameSuffix: BranchChangesOpener.fileNameSuffix
            )
        )
    }

    private static func refListing(_ rows: [(String, String)]) -> BoundedCommandResult {
        .success(Data(rows.map { "\($0.0)\t\($0.1)" }.joined(separator: "\n").utf8))
    }

    private static func repositorySnapshot(
        root: URL,
        head: String = String(repeating: "a", count: 40),
        base: String = String(repeating: "b", count: 40),
        headRef: String = "refs/heads/feature/x"
    ) -> BoundedCommandResult {
        .success(Data("\(root.path)\n\(head)\n\(base)\n\(headRef)\n".utf8))
    }
}

extension BranchChangesOpenerTests {
    // MARK: - The subprocess gate

    enum SubprocessAdmissionCase: String, CaseIterable {
        case remotePaneRunsNothing
        case nonRepositoryRunsNothing
        case unvalidatedRepositoryRunsNothing
    }

    @Test(arguments: SubprocessAdmissionCase.allCases)
    func subprocessAdmission(_ scenario: SubprocessAdmissionCase) async throws {
        switch scenario {
        case .remotePaneRunsNothing:
            let repository = try ValidatedRepository()
            defer { repository.remove() }
            let runner = SpyGitRunner(responses: [:])
            let target = try #require(RemoteTarget(parsing: "user@host"))
            let result = await opener(runner, cacheDirectory: repository.cacheDirectory).open(
                session: session(
                    workingDirectory: repository.root.path,
                    executionPlan: .ssh(SSHExecution(target: target))
                )
            )
            #expect(result == .failure(.remotePane))
            #expect(runner.invocations.isEmpty)
        case .nonRepositoryRunsNothing:
            let temporary = try TemporaryDirectory(prefix: "awesomux-branch-changes")
            defer { withExtendedLifetime(temporary) {} }
            let runner = SpyGitRunner(responses: [:])
            let result = await opener(runner, cacheDirectory: temporary.url).open(
                session: session(workingDirectory: temporary.url.path)
            )
            #expect(result == .failure(.noRepository))
            #expect(runner.invocations.isEmpty)
        case .unvalidatedRepositoryRunsNothing:
            let temporary = try TemporaryDirectory(prefix: "awesomux-branch-changes")
            defer { withExtendedLifetime(temporary) {} }
            let root = temporary.url.appending(path: "hostile", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            // A `.git` with no HEAD, no objects, and no refs: a marker the display
            // path trusts and the subprocess gate does not.
            try FileManager.default.createDirectory(
                at: root.appending(path: ".git", directoryHint: .isDirectory),
                withIntermediateDirectories: true
            )
            let runner = SpyGitRunner(responses: [:])
            let result = await opener(runner, cacheDirectory: temporary.url).open(
                session: session(workingDirectory: root.path)
            )
            #expect(result == .failure(.unvalidatedRepository))
            #expect(runner.invocations.isEmpty)
        }
    }

    enum ValidatedPaneRootCase: String, CaseIterable {
        case everyInvocationUsesTheValidatedRoot
        case openUsesExplicitPane
    }

    @Test(arguments: ValidatedPaneRootCase.allCases)
    func validatedPaneRoot(_ scenario: ValidatedPaneRootCase) async throws {
        switch scenario {
        case .everyInvocationUsesTheValidatedRoot:
            try await checkEveryInvocationUsesTheValidatedRoot()
        case .openUsesExplicitPane:
            try await checkOpenUsesExplicitPane()
        }
    }

    private func checkEveryInvocationUsesTheValidatedRoot() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        let nested = repository.root.appending(path: "deep/nested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let runner = SpyGitRunner(responses: [
            .refs: [Self.refListing([("refs/remotes/origin/main", "")])], .diff: [.success(Data("+diff\n".utf8))],
        ])
        _ = await opener(runner, cacheDirectory: repository.cacheDirectory).open(
            session: session(workingDirectory: nested.path)
        )

        let expected = repository.root.resolvingSymlinksInPath().standardizedFileURL.path
        for invocation in runner.invocations {
            #expect(invocation.directory.standardizedFileURL.path == expected)
        }
    }

    private func checkOpenUsesExplicitPane() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        let target = try #require(RemoteTarget(parsing: "user@host"))
        // The active pane is remote: consulting it instead of the explicit pane
        // short-circuits to `.remotePane` before a single command runs.
        let active = TerminalPane(
            title: "ssh",
            workingDirectory: "/tmp",
            executionPlan: .ssh(SSHExecution(target: target))
        )
        let explicit = TerminalPane(
            title: "zsh",
            workingDirectory: repository.root.path,
            executionPlan: .local
        )
        var session = TerminalSession(
            title: "s",
            workingDirectory: "/tmp",
            layout: .split(
                TerminalSplit(orientation: .horizontal, first: .pane(active), second: .pane(explicit))
            )
        )
        session.activePaneID = active.id
        let runner = SpyGitRunner(responses: [
            .refs: [Self.refListing([("refs/remotes/origin/main", "")])], .diff: [.success(Data("+diff\n".utf8))],
        ])
        let result = await opener(runner, cacheDirectory: repository.cacheDirectory).open(
            session: session,
            pane: explicit,
            claimingSlot: { _ in true }
        )
        #expect(result.success != nil)
        let expected = repository.root.resolvingSymlinksInPath().standardizedFileURL.path
        #expect(!runner.invocations.isEmpty)
        #expect(
            runner.invocations.allSatisfy {
                $0.directory.standardizedFileURL.path == expected
            }
        )
    }
}

extension BranchChangesOpenerTests {
    // MARK: - Base resolution ladder

    struct BaseRefCase: Sendable {
        let input: String
        let truncated: Bool
        let expected: String
        let expectedRows: [String: String]?
        init(_ input: String, _ expected: String, truncated: Bool = false, rows: [String: String]? = nil) {
            self.input = input
            self.truncated = truncated
            self.expected = expected
            self.expectedRows = rows
        }
    }

    private static let baseRefCases: [BaseRefCase] =
        [
            .init(
                "refs/remotes/origin/HEAD\trefs/remotes/origin/develop\nrefs/remotes/origin/develop\t\nrefs/remotes/origin/main\t\nrefs/heads/main\t",
                "refs/remotes/origin/develop"),
            .init("refs/remotes/origin/HEAD\trefs/remotes/origin/gone\nrefs/remotes/origin/master\t", "refs/remotes/origin/master"),
            .init("refs/heads/master\t", "refs/heads/master"),
            .init("refs/heads/master\t\nrefs/heads/main\t", "refs/heads/main"),
            .init("refs/heads/master\t\nrefs/heads/main\t\nrefs/remotes/origin/master\t", "refs/remotes/origin/master"),
            .init(
                "refs/heads/master\t\nrefs/heads/main\t\nrefs/remotes/origin/master\t\nrefs/remotes/origin/main\t",
                "refs/remotes/origin/main"),
            .init(
                "refs/remotes/origin/HEAD\trefs/remotes/origin/develop\nrefs/remotes/origin/develop\t", "refs/remotes/origin/develop",
                rows: ["refs/remotes/origin/HEAD": "refs/remotes/origin/develop", "refs/remotes/origin/develop": ""]),
            .init(
                "refs/remotes/origin/develop\t\nrefs/remotes/origin/HEAD\trefs/remotes/origin/develop", "refs/remotes/origin/develop",
                rows: ["refs/remotes/origin/HEAD": "refs/remotes/origin/develop", "refs/remotes/origin/develop": ""]),
            .init(
                "refs/heads/main\t\nrefs/remotes/origin/HEAD\trefs/remotes/origin/dev\nrefs/remotes/origin/ma", "refs/heads/main",
                truncated: true, rows: ["refs/heads/main": "", "refs/remotes/origin/HEAD": "refs/remotes/origin/dev"]),
            .init(
                "refs/heads/trunk\t\nrefs/remotes/origin/main\t\n", "refs/remotes/origin/main", truncated: true,
                rows: ["refs/heads/trunk": "", "refs/remotes/origin/main": ""]),
            .init(
                "refs/remotes/origin/HEAD\trefs/remotes/origin/develop\nrefs/remotes/origin/develop\t\nrefs/remotes/origin/main\t\nrefs/remotes/origin/fea",
                "refs/remotes/origin/develop", truncated: true),
        ]
        + ["refs/heads/main", "--output=/tmp/pwned", "-x", "refs/remotes/origin/HEAD"].map {
            .init("refs/remotes/origin/HEAD\t\($0)\nrefs/heads/main\t\n--output=/tmp/pwned\t\n-x\t", "refs/heads/main")
        }

    @Test(arguments: baseRefCases)
    func baseRefLadder(scenario: BaseRefCase) {
        let rows = BranchChangesOpener.parseRefRows(Data(scenario.input.utf8), dropsLastLine: scenario.truncated)
        #expect(BranchChangesOpener.selectBaseRef(rows: rows) == scenario.expected)
        if let expectedRows = scenario.expectedRows { #expect(rows == expectedRows) }
    }

    enum FailureOutcomesCase: String, CaseIterable {
        case truncatedListingIsNotMissingBase = "truncatedListingWithNoMatchIsNotAMissingDefaultBranch"
        case noDefaultBranch
        case baseResolutionFailureIsItsOwnAnswer
        case missingGitIsNamed
        case oversizeDiffIsRefused
        case timeoutWritesNothing
        case invocationFailureIsNotReportedAsTimeout
        case nonZeroExitCarriesTheCode
        case headMovementDiscardsTheDiff
        case baseMovementDiscardsTheDiff
        case unreadableBookendFailsClosed
    }

    @Test(arguments: FailureOutcomesCase.allCases)
    func failureOutcomes(_ scenario: FailureOutcomesCase) async throws {
        switch scenario {
        case .truncatedListingIsNotMissingBase:
            try await checkTruncatedListingIsNotMissingBase()
        case .noDefaultBranch:
            try await checkNoDefaultBranch()
        case .baseResolutionFailureIsItsOwnAnswer:
            try await checkBaseResolutionFailureIsItsOwnAnswer()
        case .missingGitIsNamed:
            try await checkMissingGitIsNamed()
        case .oversizeDiffIsRefused:
            try await checkOversizeDiffIsRefused()
        case .timeoutWritesNothing:
            try await checkTimeoutWritesNothing()
        case .invocationFailureIsNotReportedAsTimeout:
            try await checkInvocationFailureIsNotReportedAsTimeout()
        case .nonZeroExitCarriesTheCode:
            try await checkNonZeroExitCarriesTheCode()
        case .headMovementDiscardsTheDiff:
            try await checkHeadMovementDiscardsTheDiff()
        case .baseMovementDiscardsTheDiff:
            try await checkBaseMovementDiscardsTheDiff()
        case .unreadableBookendFailsClosed:
            try await checkUnreadableBookendFailsClosed()
        }
    }
}

extension BranchChangesOpenerTests {
    private func checkTruncatedListingIsNotMissingBase() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        // main and master may well be in this repository — they were simply
        // past the cap. Reporting "no default branch" would assert their absence.
        let runner = SpyGitRunner(responses: [.refs: [.outputTruncated(Data("refs/heads/aardvark\t\nrefs/heads/badge".utf8))]])
        let result = await opener(runner, cacheDirectory: repository.cacheDirectory).open(
            session: session(workingDirectory: repository.root.path)
        )
        #expect(result == .failure(.baseResolutionFailed))
    }

    private func checkNoDefaultBranch() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        let runner = SpyGitRunner(responses: [.refs: [Self.refListing([("refs/heads/trunk", "")])]])
        let result = await opener(runner, cacheDirectory: repository.cacheDirectory).open(
            session: session(workingDirectory: repository.root.path)
        )
        #expect(result == .failure(.noDefaultBranch))

    }

    private func checkBaseResolutionFailureIsItsOwnAnswer() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        let runner = SpyGitRunner(responses: [.refs: [.timedOut(outputTruncated: false)]])
        let result = await opener(runner, cacheDirectory: repository.cacheDirectory).open(
            session: session(workingDirectory: repository.root.path)
        )
        #expect(result == .failure(.baseResolutionFailed))
    }

    private func checkMissingGitIsNamed() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        let runner = SpyGitRunner(responses: [.refs: [.executableNotFound]])
        let result = await opener(runner, cacheDirectory: repository.cacheDirectory).open(
            session: session(workingDirectory: repository.root.path)
        )
        #expect(result == .failure(.gitUnavailable))
    }

    private func checkOversizeDiffIsRefused() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        let cacheDirectory = repository.cacheDirectory
        let runner = SpyGitRunner(responses: [
            .refs: [Self.refListing([("refs/remotes/origin/main", "")])], .diff: [.timedOut(outputTruncated: true)],
        ])
        let result = await opener(runner, cacheDirectory: cacheDirectory).open(
            session: session(workingDirectory: repository.root.path)
        )
        #expect(result == .failure(.diffTooLarge))
        #expect(!FileManager.default.fileExists(atPath: cacheDirectory.path))
    }

    private func checkTimeoutWritesNothing() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        let cacheDirectory = repository.cacheDirectory
        let runner = SpyGitRunner(responses: [
            .refs: [Self.refListing([("refs/remotes/origin/main", "")])], .diff: [.timedOut(outputTruncated: false)],
        ])
        let result = await opener(runner, cacheDirectory: cacheDirectory).open(
            session: session(workingDirectory: repository.root.path)
        )
        #expect(result == .failure(.diffTimedOut))
        #expect(!FileManager.default.fileExists(atPath: cacheDirectory.path))
    }

    private func checkInvocationFailureIsNotReportedAsTimeout() async throws {
        for outcome in [BoundedCommandResult.spawnFailure, .outputNotDrained] {
            let repository = try ValidatedRepository()
            defer { repository.remove() }
            let runner = SpyGitRunner(responses: [.refs: [Self.refListing([("refs/remotes/origin/main", "")])], .diff: [outcome]])

            let result = await opener(runner, cacheDirectory: repository.cacheDirectory).open(
                session: session(workingDirectory: repository.root.path)
            )

            #expect(result == .failure(.diffInvocationFailed))
        }
    }

    private func checkNonZeroExitCarriesTheCode() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        let runner = SpyGitRunner(responses: [.refs: [Self.refListing([("refs/remotes/origin/main", "")])], .diff: [.nonZeroExit(129)]])
        let result = await opener(runner, cacheDirectory: repository.cacheDirectory).open(
            session: session(workingDirectory: repository.root.path)
        )
        #expect(result == .failure(.diffFailed(exitCode: 129)))
    }

    private func checkHeadMovementDiscardsTheDiff() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        let cacheDirectory = repository.cacheDirectory
        let runner = SpyGitRunner(
            responses: [.refs: [Self.refListing([("refs/remotes/origin/main", "")])], .diff: [.success(Data("+diff\n".utf8))]],
            snapshot: [
                .currentRepository,
                .snapshot(
                    Self.repositorySnapshot(
                        root: repository.root,
                        head: String(repeating: "c", count: 40)
                    )),
            ])
        let result = await opener(runner, cacheDirectory: cacheDirectory).open(
            session: session(workingDirectory: repository.root.path)
        )
        #expect(result == .failure(.repositoryChanged))
        #expect(!FileManager.default.fileExists(atPath: cacheDirectory.path))
    }

    private func checkBaseMovementDiscardsTheDiff() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        let runner = SpyGitRunner(
            responses: [.refs: [Self.refListing([("refs/remotes/origin/main", "")])], .diff: [.success(Data("+diff\n".utf8))]],
            snapshot: [
                .snapshot(Self.repositorySnapshot(root: repository.root)),
                .snapshot(
                    Self.repositorySnapshot(
                        root: repository.root,
                        base: String(repeating: "c", count: 40)
                    )),
            ])

        let result = await opener(runner, cacheDirectory: repository.cacheDirectory).open(
            session: session(workingDirectory: repository.root.path)
        )

        #expect(result == .failure(.repositoryChanged))
        #expect(!FileManager.default.fileExists(atPath: repository.cacheDirectory.path))
    }

    private func checkUnreadableBookendFailsClosed() async throws {
        let repository = try ValidatedRepository()
        defer { repository.remove() }
        let runner = SpyGitRunner(
            responses: [.refs: [Self.refListing([("refs/remotes/origin/main", "")])], .diff: [.success(Data("+diff\n".utf8))]],
            snapshot: [.currentRepository, .snapshot(.spawnFailure)])
        let result = await opener(runner, cacheDirectory: repository.cacheDirectory).open(
            session: session(workingDirectory: repository.root.path)
        )
        #expect(result == .failure(.repositoryChanged))
    }
}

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
        let store = SessionStore(
            restoring: SessionSnapshot(
                groups: [SessionGroup(name: "ops", sessions: [workspace])],
                selectedSessionID: workspace.id
            )
        )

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
}

extension BranchChangesOpenerTests {
    // MARK: - Integration

    @Test("a .git file redirected to an unrelated repository is refused")
    func redirectedOrdinaryRepositoryIsRefused() async throws {
        let fixture = try GitFixture()
        defer { fixture.remove() }
        let attacker = fixture.root.appending(path: "attacker", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: attacker, withIntermediateDirectories: true)
        try Data("gitdir: \(fixture.repository.path)/.git\n".utf8)
            .write(to: attacker.appending(path: ".git"))
        let cache = fixture.root.appending(path: "cache", directoryHint: .isDirectory)
        let runner = RecordingGitRunner(
            BoundedLocalGitCommandRunner(timeout: .seconds(30))
        )
        let opener = BranchChangesOpener(
            runner: runner,
            cache: GeneratedDocumentCache(
                cacheDirectoryURL: cache,
                fileNameSuffix: BranchChangesOpener.fileNameSuffix
            )
        )

        let result = await opener.open(
            session: session(workingDirectory: attacker.path),
            claimingSlot: { _ in true }
        )

        #expect(result == .failure(.unvalidatedRepository))
        #expect(!FileManager.default.fileExists(atPath: cache.path))
        #expect(
            runner.invocations.contains {
                $0.arguments
                    == ["--no-optional-locks", "config", "--path", "--get", "core.worktree"]
                    && $0.directory == attacker
            }
        )
    }

    @Test("an ambiguous short ref name still opens branch changes")
    func ambiguousShortRefNameStillOpens() async throws {
        let fixture = try GitFixture()
        defer { fixture.remove() }
        try fixture.git(["checkout", "-q", "-b", "feature/x"])
        try fixture.git(["tag", "feature/x"])
        try fixture.commit(file: "a.txt", contents: "changed\n", message: "work")
        let cache = fixture.root.appending(path: "cache", directoryHint: .isDirectory)
        let opener = BranchChangesOpener(
            runner: BoundedLocalGitCommandRunner(timeout: .seconds(30)),
            cache: GeneratedDocumentCache(
                cacheDirectoryURL: cache,
                fileNameSuffix: BranchChangesOpener.fileNameSuffix
            )
        )

        let result = await opener.open(
            session: session(workingDirectory: fixture.repository.path),
            claimingSlot: { _ in true }
        )

        #expect(result.success?.identity.gitBranch == "feature/x")
    }

    /// The one test that runs REAL git. Everything above stubs the runner, so
    /// nothing above would notice if the production argv were rejected — and
    /// `git diff` exits 129 for the option order this feature very nearly used.
    enum RealGitCase: String, CaseIterable {
        case productionArgvWorksAgainstRealGit
        case realOriginHeadResolvesToDevelop
    }

    @Test(arguments: RealGitCase.allCases)
    func realGit(_ scenario: RealGitCase) async throws {
        switch scenario {
        case .productionArgvWorksAgainstRealGit:
            let fixture = try GitFixture()
            defer { fixture.remove() }
            try fixture.git(["checkout", "-q", "-b", "feature/x"])
            let path = "café note.txt"
            try fixture.commit(file: path, contents: "changed\n", message: "work")
            try fixture.git(["config", "diff.noprefix", "true"])
            try fixture.git(["config", "diff.outputIndicatorNew", ">"])

            let runner = BoundedLocalGitCommandRunner(timeout: .seconds(30))
            let diff = await runner.run(
                arguments: BranchChangesOpener.diffArguments(baseRef: "refs/heads/main"),
                inDirectory: fixture.repository
            )
            let data = try #require(diff.completeData)
            let file = try #require(UnifiedPatch(data: data).files.first)
            #expect(file.path == path)
            #expect(file.row(at: .init(path: path, side: .new, line: 1))?.text == "changed")

            let workingTree = await runner.run(
                arguments: BranchChangesOpener.diffArguments(baseRef: "refs/heads/main", comparison: .workingTree),
                inDirectory: fixture.repository
            )
            let workingTreeData = try #require(workingTree.completeData)
            #expect(UnifiedPatch(data: workingTreeData).files.isEmpty)
        case .realOriginHeadResolvesToDevelop:
            let fixture = try GitFixture()
            defer { fixture.remove() }
            try fixture.git(["checkout", "-q", "-b", "develop"])
            try fixture.commit(file: "b.txt", contents: "b\n", message: "develop work")
            try fixture.git(["checkout", "-q", "main"])

            let clone = fixture.root.appending(path: "clone", directoryHint: .isDirectory)
            try fixture.git(["clone", "-q", fixture.repository.path, clone.path], cwd: fixture.root)
            try fixture.git(
                ["remote", "set-head", "origin", "develop"], cwd: clone)

            let opener = BranchChangesOpener(
                runner: BoundedLocalGitCommandRunner(timeout: .seconds(30)),
                cache: GeneratedDocumentCache(
                    cacheDirectoryURL: fixture.root.appending(path: "cache", directoryHint: .isDirectory),
                    fileNameSuffix: BranchChangesOpener.fileNameSuffix
                )
            )
            let base = await opener.resolveBaseRef(inDirectory: clone)
            #expect(base == .success("refs/remotes/origin/develop"))
        }
    }

}

// MARK: - Test doubles

private extension Result where Success == OpenedBranchChanges, Failure == BranchChangesFailure {
    var success: OpenedBranchChanges? {
        guard case .success(let value) = self else { return nil }
        return value
    }
}

private extension BranchChangesOpener {
    /// Test-only: the app addresses `open` by pane, but every test that is not
    /// about pane selection means "the session's active pane".
    func open(
        session: TerminalSession,
        claimingSlot: @Sendable (String) -> Bool
    ) async -> Result<OpenedBranchChanges, BranchChangesFailure> {
        await open(
            session: session,
            pane: session.activePane
                ?? TerminalPane(
                    title: session.title,
                    workingDirectory: session.workingDirectory,
                    executionPlan: .local
                ),
            claimingSlot: claimingSlot
        )
    }

    /// The uncontended case, which is every test that is not about the slot
    /// gate. Test-only: `open` takes the claim with no default precisely so the
    /// app cannot silently skip it.
    func open(
        session: TerminalSession
    ) async -> Result<OpenedBranchChanges, BranchChangesFailure> {
        await open(session: session, claimingSlot: { _ in true })
    }
}

private final class SpyGitRunner: LocalGitCommandRunning, @unchecked Sendable {
    struct Invocation: Sendable {
        let arguments: [String]
        let directory: URL
    }

    private let lock = NSLock()
    enum Command: Hashable { case refs, snapshot, diff }
    enum SnapshotResponse {
        case currentRepository
        case snapshot(BoundedCommandResult)
    }

    private var responses: [Command: [BoundedCommandResult]]
    private var snapshots: [SnapshotResponse]
    private var recorded: [Invocation] = []

    init(responses: [Command: [BoundedCommandResult]], snapshot: [SnapshotResponse] = []) {
        self.responses = responses
        snapshots = snapshot
    }

    var invocations: [Invocation] { lock.withLock { recorded } }

    func run(arguments: [String], inDirectory directory: URL) async -> BoundedCommandResult {
        lock.withLock {
            recorded.append(Invocation(arguments: arguments, directory: directory))
            if arguments.contains("--show-toplevel") {
                if !snapshots.isEmpty, case .snapshot(let result) = snapshots.removeFirst() { return result }
                return .success(
                    Data(
                        "\(directory.path)\n\(String(repeating: "a", count: 40))\n\(String(repeating: "b", count: 40))\n\(Self.headRef(in: directory))\n"
                            .utf8))
            }
            let command: Command
            if arguments.contains("for-each-ref") {
                command = .refs
            } else if arguments.contains("diff") {
                command = .diff
            } else {
                Issue.record("unexpected git argv: \(arguments)"); return .spawnFailure
            }
            guard var remaining = responses[command], !remaining.isEmpty else {
                Issue.record("no response for git argv: \(arguments)")
                return .spawnFailure
            }
            let response = remaining.removeFirst()
            responses[command] = remaining
            return response
        }
    }

    private static func headRef(in directory: URL) -> String {
        let head = directory.appending(path: ".git/HEAD")
        guard let value = try? String(contentsOf: head, encoding: .utf8),
            value.hasPrefix("ref: refs/heads/")
        else { return "HEAD" }
        return
            value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "ref: ", with: "")
    }
}

private final class RecordingGitRunner: LocalGitCommandRunning, @unchecked Sendable {
    struct Invocation: Sendable {
        let arguments: [String]
        let directory: URL
    }

    private let underlying: any LocalGitCommandRunning
    private let lock = NSLock()
    private var recorded: [Invocation] = []

    init(_ underlying: any LocalGitCommandRunning) {
        self.underlying = underlying
    }

    var invocations: [Invocation] {
        lock.withLock { recorded }
    }

    func run(arguments: [String], inDirectory directory: URL) async -> BoundedCommandResult {
        lock.withLock {
            recorded.append(Invocation(arguments: arguments, directory: directory))
        }
        return await underlying.run(arguments: arguments, inDirectory: directory)
    }
}

/// A real git repository on disk, for the two integration tests.
private final class GitFixture {
    let root: URL
    let repository: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(
                path: "awesomux-branch-changes-\(UUID().uuidString)", directoryHint: .isDirectory)
        repository = root.appending(path: "primary", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"])
        try commit(file: "a.txt", contents: "original\n", message: "initial")
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func commit(file: String, contents: String, message: String) throws {
        try Data(contents.utf8).write(to: repository.appending(path: file))
        try git(["add", file])
        try git(["commit", "-q", "-m", message])
    }

    func git(_ arguments: [String], cwd: URL? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments =
            [
                "-c", "user.name=awesoMux Tests",
                "-c", "user.email=tests@awesomux.local",
                "-c", "commit.gpgsign=false",
                "-c", "protocol.file.allow=always",
            ] + arguments
        process.currentDirectoryURL = cwd ?? repository
        process.environment = [
            "PATH": "/usr/bin:/bin",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_PAGER": "cat",
            "PAGER": "cat",
            "HOME": root.path,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        try process.waitUntilExitEventually()
        guard process.terminationStatus == 0 else {
            throw GitFixtureError(command: arguments, status: process.terminationStatus)
        }
    }
}

private struct GitFixtureError: Error {
    let command: [String]
    let status: Int32
}
