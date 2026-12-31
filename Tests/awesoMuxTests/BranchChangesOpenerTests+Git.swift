import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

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
