import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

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
        case .headMovementDiscardsTheDiff, .baseMovementDiscardsTheDiff, .unreadableBookendFailsClosed:
            try await checkBookendFailure(scenario)
        }
    }

    private func checkBookendFailure(_ scenario: FailureOutcomesCase) async throws {
        switch scenario {
        case .headMovementDiscardsTheDiff:
            try await checkHeadMovementDiscardsTheDiff()
        case .baseMovementDiscardsTheDiff:
            try await checkBaseMovementDiscardsTheDiff()
        case .unreadableBookendFailsClosed:
            try await checkUnreadableBookendFailsClosed()
        default:
            Issue.record("Expected a bookend failure")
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
