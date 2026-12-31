import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

// MARK: - Test doubles

extension Result where Success == OpenedBranchChanges, Failure == BranchChangesFailure {
    var success: OpenedBranchChanges? {
        guard case .success(let value) = self else { return nil }
        return value
    }
}

extension BranchChangesOpener {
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

final class SpyGitRunner: LocalGitCommandRunning, @unchecked Sendable {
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

    var responses: [Command: [BoundedCommandResult]]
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

    static func headRef(in directory: URL) -> String {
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

final class RecordingGitRunner: LocalGitCommandRunning, @unchecked Sendable {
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
final class GitFixture {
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
