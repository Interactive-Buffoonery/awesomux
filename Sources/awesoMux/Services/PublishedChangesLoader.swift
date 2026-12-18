import AwesoMuxCore
import Foundation

struct PublishedChangesRevision: Codable, Equatable, Hashable, Sendable {
    let base: String
    let head: String
    let seenAt: Date

    init?(base: String, head: String, seenAt: Date = .now) {
        guard Self.isObjectID(base), Self.isObjectID(head) else { return nil }
        self.base = base.lowercased()
        self.head = head.lowercased()
        self.seenAt = seenAt
    }

    func matches(_ other: Self) -> Bool { base == other.base && head == other.head }

    static func isObjectID(_ value: String) -> Bool {
        [40, 64].contains(value.utf8.count)
            && value.utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0)
            }
    }
}

enum PublishedChangesComparison: String, CaseIterable, Identifiable, Sendable {
    case entire
    case firstSeen
    case comparePushes
    case sinceReview

    var id: Self { self }
}

struct PublishedChangesSnapshot: Sendable {
    let revision: PublishedChangesRevision
    let from: String
    let to: String
    let comparison: PublishedChangesComparison
    let patch: UnifiedPatch
    let fallback: PublishedChangesFallback?
    let credentialGeneration: UUID
}

enum PublishedChangesFallback: Sendable {
    case missingCheckpoint
    case changedBase
    case rewrittenHistory
    case unavailableCheckpoint
}

enum PublishedChangesFailure: Error {
    case identityChanged
    case unsupportedComparison
    case tooLarge
    case rewrittenHistory
}

enum PublishedChangesLoader {
    private struct Range {
        let start: String
        let end: String
        let requiresAncestry: Bool
    }

    private struct CompareResponse: Decodable {
        struct Commit: Decodable {
            let sha: String
        }

        struct Change: Decodable {
            let filename: String
            let previousFilename: String?
            let status: String
            let patch: String?
            let changes: Int

            enum CodingKeys: String, CodingKey {
                case filename, status, patch, changes
                case previousFilename = "previous_filename"
            }
        }

        let status: String
        let baseCommit: Commit
        let mergeBaseCommit: Commit
        let files: [Change]?

        enum CodingKeys: String, CodingKey {
            case status, files
            case baseCommit = "base_commit"
            case mergeBaseCommit = "merge_base_commit"
        }
    }

    private static let maximumBytes = BranchChangesOpener.diffMaximumOutputBytes

    // Grafts and replacement refs could change the merge base without
    // changing the input object IDs. Partial clones may implicitly fetch.
    private static let git = BoundedCommandRunner(
        executableCandidates: ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/usr/bin/git"],
        timeout: BranchChangesOpener.diffTimeout,
        maxOutputBytes: maximumBytes,
        environment: {
            var environment = BoundedLocalGitCommandRunner.scrubbing(ProcessInfo.processInfo.environment)
            environment["GIT_GRAFT_FILE"] = "/dev/null"
            environment["GIT_NO_LAZY_FETCH"] = "1"
            environment["GIT_ALLOW_PROTOCOL"] = ""
            return environment
        }()
    )

    static func load(
        repository: ForgeRepository, number: Int, revision: PublishedChangesRevision, expectedFileCount: Int?,
        comparison: PublishedChangesComparison, firstSeen: PublishedChangesRevision?, reviewed: PublishedChangesRevision?,
        localSource: ForgeDiscovery.Source?, credentialGeneration: UUID
    ) async throws -> PublishedChangesSnapshot {
        try await verify(repository, credentialGeneration)
        let entire = Range(start: revision.base, end: revision.head, requiresAncestry: false)
        let range: Range
        switch comparison {
        case .entire:
            range = entire
        case .firstSeen:
            guard let firstSeen else { throw PublishedChangesFailure.unsupportedComparison }
            range = Range(start: firstSeen.base, end: firstSeen.head, requiresAncestry: false)
        case .comparePushes, .sinceReview:
            let checkpoint = comparison == .comparePushes ? firstSeen : reviewed
            let unavailable: PublishedChangesFallback?
            if let checkpoint {
                unavailable = checkpoint.base == revision.base ? nil : .changedBase
            } else {
                unavailable = .missingCheckpoint
            }
            if let unavailable {
                return try await load(
                    range: entire, revision: revision, comparison: .entire, fallback: unavailable,
                    repository: repository, number: number, expectedFileCount: expectedFileCount,
                    localSource: localSource, credentialGeneration: credentialGeneration
                )
            }
            guard let checkpoint else { throw PublishedChangesFailure.unsupportedComparison }
            range = Range(start: checkpoint.head, end: revision.head, requiresAncestry: true)
        }

        do {
            return try await load(
                range: range, revision: revision, comparison: comparison, fallback: nil,
                repository: repository, number: number,
                expectedFileCount: comparison == .entire ? expectedFileCount : nil,
                localSource: localSource, credentialGeneration: credentialGeneration
            )
        } catch  where range.requiresAncestry {
            let fallback: PublishedChangesFallback
            switch error {
            case PublishedChangesFailure.rewrittenHistory:
                fallback = .rewrittenHistory
            case ForgeError.notFound:
                fallback = .unavailableCheckpoint
            default:
                throw error
            }
            return try await load(
                range: entire, revision: revision, comparison: .entire, fallback: fallback,
                repository: repository, number: number, expectedFileCount: expectedFileCount,
                localSource: localSource, credentialGeneration: credentialGeneration
            )
        }
    }

    private static func load(
        range: Range, revision: PublishedChangesRevision, comparison: PublishedChangesComparison,
        fallback: PublishedChangesFallback?, repository: ForgeRepository, number: Int,
        expectedFileCount: Int?, localSource: ForgeDiscovery.Source?, credentialGeneration: UUID
    ) async throws -> PublishedChangesSnapshot {
        guard PublishedChangesRevision.isObjectID(range.start), PublishedChangesRevision.isObjectID(range.end),
            number > 0, SourceControlRemote.normalizedSlug(repository.slug) == repository.slug
        else { throw PublishedChangesFailure.unsupportedComparison }

        let patch: UnifiedPatch
        let from: String
        if range.start == range.end {
            patch = UnifiedPatch(data: Data())
            from = range.start
        } else if let localSource, let local = try await localPatch(range, root: localSource.root),
            await isCurrent(localSource, repository: repository),
            expectedFileCount.map({ $0 == local.patch.files.count }) ?? true
        {
            patch = local.patch
            from = local.from
        } else {
            (patch, from) = try await providerPatch(
                range, repository: repository, number: number, expectedFileCount: expectedFileCount,
                credentialGeneration: credentialGeneration
            )
        }

        try await verify(repository, credentialGeneration)
        return PublishedChangesSnapshot(
            revision: revision, from: from, to: range.end, comparison: comparison, patch: patch,
            fallback: fallback, credentialGeneration: credentialGeneration
        )
    }

    static func localSource(
        workspace: TerminalSession?, repository: ForgeRepository
    ) async -> ForgeDiscovery.Source? {
        guard let workspace, let pane = workspace.activePane,
            pane.executionPlan == .local, pane.remotePresentationHost == nil
        else { return nil }
        let model = await Task.detached(priority: .utility) { TerminalPathBarModel.make(session: workspace) }.value
        guard !Task.isCancelled, let root = model.validatedRepoRootPath, let branch = model.gitBranch,
            let source = try? await ForgeDiscovery.source(repoRoot: root, branch: branch),
            source.head == repository || source.upstream == repository
        else { return nil }
        return source
    }

    private static func isCurrent(_ source: ForgeDiscovery.Source, repository: ForgeRepository) async -> Bool {
        guard let current = try? await ForgeDiscovery.source(repoRoot: source.root, branch: source.branch),
            current.head == source.head, current.upstream == source.upstream
        else { return false }
        return current.head == repository || current.upstream == repository
    }

    private static func localPatch(_ range: Range, root: String) async throws -> (patch: UnifiedPatch, from: String)? {
        let history = await command(["rev-parse", "--is-shallow-repository"], root: root)
        guard decoded(history) == "false" else { return nil }
        let promisor = await command(
            ["config", "--get-regexp", "^extensions\\.partialclone$|^remote\\..*\\.promisor$"], root: root
        )
        guard promisor == .nonZeroExit(1) else { return nil }
        if range.requiresAncestry {
            let ancestry = await command(["merge-base", "--is-ancestor", range.start, range.end], root: root)
            guard ancestry.completeData != nil else { return nil }
        }
        let mergeBase = await command(["merge-base", "--all", range.start, range.end], root: root)
        guard let from = decoded(mergeBase), PublishedChangesRevision.isObjectID(from) else { return nil }

        let diff = await command(
            [
                "-c", "diff.external=", "-c", "diff.suppressBlankEmpty=false",
                "diff", "--no-ext-diff", "--no-textconv", "--no-color",
                "--src-prefix=a/", "--dst-prefix=b/", "--unified=3", "--diff-algorithm=myers",
                "--find-renames", "--submodule=short", "--ignore-submodules=none", from, range.end, "--",
            ], root: root)
        try Task.checkCancellation()
        guard let bytes = diff.completeData else { return nil }
        let patch = UnifiedPatch(data: bytes)
        guard bytes.isEmpty || !patch.files.isEmpty else { return nil }
        return (patch, from)
    }

    private static func providerPatch(
        _ range: Range, repository: ForgeRepository, number: Int,
        expectedFileCount: Int?, credentialGeneration: UUID
    ) async throws -> (UnifiedPatch, String) {
        // Compare's file list is returned on its first page only. SHA-based URLs
        // keep this read independent of later pushes or branch name changes.
        let response = try await ForgeClient.shared.requestWithIdentity(
            repository.profile,
            request: .rest(
                path: "/repos/\(repository.slug)/compare/\(range.start)...\(range.end)",
                query: [URLQueryItem(name: "per_page", value: "1"), URLQueryItem(name: "page", value: "1")],
                resourceKey: "published-compare:\(repository.slug):\(number):\(range.start):\(range.end)",
                minimumAge: 3600
            ),
            intent: .explicit
        )
        guard response.credentialGeneration == credentialGeneration else { throw PublishedChangesFailure.identityChanged }
        guard response.data.count <= maximumBytes else { throw PublishedChangesFailure.tooLarge }
        guard let payload = try? JSONDecoder().decode(CompareResponse.self, from: response.data),
            payload.baseCommit.sha.lowercased() == range.start,
            PublishedChangesRevision.isObjectID(payload.mergeBaseCommit.sha),
            ["ahead", "behind", "diverged", "identical"].contains(payload.status),
            let files = payload.files, files.count <= 300
        else { throw PublishedChangesFailure.unsupportedComparison }

        let mergeBase = payload.mergeBaseCommit.sha.lowercased()
        if range.requiresAncestry, mergeBase != range.start || !["ahead", "identical"].contains(payload.status) {
            throw PublishedChangesFailure.rewrittenHistory
        }
        let providerFiles = try files.map { file -> UnifiedPatch.ProviderFile in
            let status: UnifiedPatch.ProviderFile.Status
            switch file.status {
            case "added": status = .added
            case "removed": status = .deleted
            case "modified", "changed", "renamed", "copied", "unchanged": status = .modified
            default: throw PublishedChangesFailure.unsupportedComparison
            }
            guard isRepositoryPath(file.filename),
                file.previousFilename.map(isRepositoryPath) ?? true,
                file.changes >= 0
            else { throw PublishedChangesFailure.unsupportedComparison }
            return UnifiedPatch.ProviderFile(
                path: file.filename, previousPath: file.previousFilename, patch: file.patch, status: status
            )
        }
        let patch = UnifiedPatch(providerFiles: providerFiles, isTruncated: false)
        let incomplete =
            files.count == 300 || (expectedFileCount.map { $0 != files.count } ?? false)
            || zip(files, patch.files).contains { entry, parsed in
                entry.changes != parsed.addedCount + parsed.deletedCount
                    || parsed.hunks.contains { !$0.isComplete }
            }
        return (incomplete ? UnifiedPatch(providerFiles: providerFiles, isTruncated: true) : patch, mergeBase)
    }

    private static func isRepositoryPath(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count <= 4096 && !path.contains("\0")
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".."
            }
    }

    private static func command(_ arguments: [String], root: String) async -> BoundedCommandResult {
        await git.runDetailed(
            arguments: [
                "--no-optional-locks", "--no-replace-objects", "-c", "core.fsmonitor=false", "-c", "core.commitGraph=false",
            ] + arguments, inDirectory: root
        )
    }

    private static func decoded(_ result: BoundedCommandResult) -> String? {
        result.completeData.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .newlines)
    }

    private static func verify(_ repository: ForgeRepository, _ credentialGeneration: UUID) async throws {
        try Task.checkCancellation()
        guard await ForgeClient.shared.currentCredentialGeneration(for: repository.profile) == credentialGeneration
        else { throw PublishedChangesFailure.identityChanged }
    }
}
