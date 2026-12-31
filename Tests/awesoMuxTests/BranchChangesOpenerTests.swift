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
    final class ValidatedRepository {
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

    func session(workingDirectory: String, executionPlan: PaneExecutionPlan = .local)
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

    func opener(_ runner: SpyGitRunner, cacheDirectory: URL) -> BranchChangesOpener {
        BranchChangesOpener(
            runner: runner,
            cache: GeneratedDocumentCache(
                cacheDirectoryURL: cacheDirectory,
                fileNameSuffix: BranchChangesOpener.fileNameSuffix
            )
        )
    }

    static func refListing(_ rows: [(String, String)]) -> BoundedCommandResult {
        .success(Data(rows.map { "\($0.0)\t\($0.1)" }.joined(separator: "\n").utf8))
    }

    static func repositorySnapshot(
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
