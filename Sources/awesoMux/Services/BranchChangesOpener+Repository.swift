import AwesoMuxCore
import Foundation
import SecureFileIO

extension BranchChangesOpener {
    struct UntrackedFiles: Sendable {
        let paths: [String]
        let isTruncated: Bool
    }

    func untrackedFiles(session: TerminalSession, pane: TerminalPane, cacheURL: URL) async -> UntrackedFiles? {
        guard let root = await boundUntrackedRoot(session: session, pane: pane, cacheURL: cacheURL) else { return nil }
        let result = await runner.run(arguments: Self.untrackedArguments, inDirectory: root)
        let data: Data
        var truncated = false
        switch result {
        case let .success(complete):
            data = complete
        case let .outputTruncated(partial):
            data = partial
            truncated = true
        default:
            return nil
        }
        let paths = data.split(separator: 0, omittingEmptySubsequences: false).dropLast()
        let limit = 100
        let displayed = paths.prefix(limit).compactMap { String(bytes: $0, encoding: .utf8) }
        return UntrackedFiles(
            paths: displayed,
            isTruncated: truncated || paths.count > displayed.count
        )
    }

    func untrackedPreview(
        path: String, session: TerminalSession, pane: TerminalPane, cacheURL: URL
    ) async -> String? {
        guard let root = await boundUntrackedRoot(session: session, pane: pane, cacheURL: cacheURL),
            !path.hasPrefix("/"), !path.contains("\0"),
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                !$0.isEmpty && $0 != "." && $0 != ".."
            }),
            case let .success(matches) = await runner.run(
                arguments: Self.untrackedArguments + [path],
                inDirectory: root
            ),
            matches == Data((path + "\0").utf8),
            !Task.isCancelled
        else { return nil }
        let file = root.appending(path: path)
        guard let handle = try? SecureFileReader.open(at: file, symlinkPolicy: .rejectFinalComponent),
            handle.resolvedURL.standardizedFileURL.path == file.standardizedFileURL.path,
            let bytes = try? handle.read(maximumBytes: 32 * 1024),
            let text = String(data: bytes, encoding: .utf8),
            !text.contains("\0")
        else { return nil }
        return UnifiedPatch.displayText(text, preservingTabs: true, preservingLineBreaks: true)
    }

    private static let untrackedArguments = [
        "--no-optional-locks", "--literal-pathspecs", "-c", "core.fsmonitor=false",
        "ls-files", "--others", "--exclude-standard", "-z", "--",
    ]

    private func boundUntrackedRoot(session: TerminalSession, pane: TerminalPane, cacheURL: URL) async -> URL? {
        guard case .local = pane.executionPlan, pane.remotePresentationHost == nil else { return nil }
        let model = TerminalPathBarModel.make(pane: pane, session: session)
        guard let path = model.validatedRepoRootPath else { return nil }
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        guard !Task.isCancelled, await redirectedGitDirectoryIsBoundToRoot(root) else { return nil }
        let workingKey = Self.cacheIdentityKey(validatedRepoRootPath: path, gitBranch: model.gitBranch, baseRef: "HEAD")
        if cache.fileURL(cacheIdentityKey: workingKey).standardizedFileURL != cacheURL.standardizedFileURL {
            guard case let .success(base) = await resolveBaseRef(inDirectory: root) else { return nil }
            let key = Self.cacheIdentityKey(validatedRepoRootPath: path, gitBranch: model.gitBranch, baseRef: base)
            guard cache.fileURL(cacheIdentityKey: key).standardizedFileURL == cacheURL.standardizedFileURL else { return nil }
        }
        return root
    }

    struct RepositorySnapshot: Equatable {
        let rootURL: URL
        let headObjectID: String
        let baseObjectID: String
        let headRef: String
    }

    /// Reads the repository identity and both compared object IDs in one Git
    /// process. The top-level check catches a checkout identity change; the
    /// separate gitdir/worktree binding check above handles redirected `.git`
    /// files because Git itself reports the invoking directory for that shape.
    func repositorySnapshot(
        inDirectory directory: URL,
        baseRef: String
    ) async -> RepositorySnapshot? {
        let result = await runner.run(
            arguments: [
                "--no-optional-locks",
                "rev-parse",
                "--path-format=absolute",
                "--show-toplevel",
                "HEAD",
                baseRef,
                "--symbolic-full-name",
                "HEAD",
            ],
            inDirectory: directory
        )
        guard case .success(let data) = result,
            let output = String(data: data, encoding: .utf8)
        else { return nil }
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == 5, lines.last?.isEmpty == true else { return nil }
        let headObjectID = String(lines[1])
        let baseObjectID = String(lines[2])
        guard Self.isObjectID(headObjectID), Self.isObjectID(baseObjectID) else { return nil }
        return RepositorySnapshot(
            rootURL: URL(fileURLWithPath: String(lines[0]), isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL,
            headObjectID: headObjectID,
            baseObjectID: baseObjectID,
            headRef: String(lines[3])
        )
    }

    private static func isObjectID(_ value: String) -> Bool {
        (value.count == 40 || value.count == 64) && value.allSatisfy(\.isHexDigit)
    }

    /// A `.git` file normally identifies either a linked worktree (whose
    /// backlink `TerminalPathBarModel` already verifies) or a submodule admin
    /// directory with an explicit `core.worktree`. A pointer to an unrelated
    /// ordinary repository also passes Git's basic shape checks, but Git then
    /// treats the invoking directory as that repository's work tree and a diff
    /// can disclose its index. Require the explicit worktree binding for that
    /// full-admin-directory shape.
    func redirectedGitDirectoryIsBoundToRoot(_ rootURL: URL) async -> Bool {
        let dotGit = rootURL.appending(path: ".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else {
            return false
        }
        if isDirectory.boolValue { return true }

        guard let handle = try? FileHandle(forReadingFrom: dotGit) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4097),
            data.count <= 4096,
            let line = String(data: data, encoding: .utf8)?
                .split(separator: "\n", omittingEmptySubsequences: false).first
        else { return false }
        let marker = "gitdir:"
        let declaration = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard declaration.hasPrefix(marker) else { return false }
        let path = declaration.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return false }
        let adminDirectory =
            (path.hasPrefix("/")
            ? URL(fileURLWithPath: path, isDirectory: true)
            : rootURL.appending(path: path, directoryHint: .isDirectory))
            .resolvingSymlinksInPath().standardizedFileURL

        // The existing validator requires a linked-worktree backlink to this
        // exact `.git` file. Do not impose `core.worktree` on that valid shape.
        if FileManager.default.fileExists(
            atPath: adminDirectory.appending(path: "commondir").path
        ) {
            return true
        }

        let result = await runner.run(
            arguments: ["--no-optional-locks", "config", "--path", "--get", "core.worktree"],
            inDirectory: rootURL
        )
        guard case .success(let data) = result,
            let output = String(data: data, encoding: .utf8)
        else { return false }
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == 2, lines.last?.isEmpty == true, !lines[0].isEmpty else { return false }
        let configured = URL(
            fileURLWithPath: String(lines[0]),
            relativeTo: adminDirectory
        ).resolvingSymlinksInPath().standardizedFileURL
        return configured == rootURL.resolvingSymlinksInPath().standardizedFileURL
    }
}
