import Foundation

struct ForgePullRequestMatch: Sendable {
    let target: ForgeRepository
    let head: ForgeRepository
    let headBranch: String
    let info: PullRequestInfo
    let credentialGeneration: UUID

    var number: Int { info.number }
}

enum ForgeDiscoveryError: Error {
    case noRemote
    case sourceChanged
    case ambiguousPullRequest
    case invalidResponse
}

@MainActor
enum ForgeDiscovery {
    struct Source: Equatable, Sendable {
        let root: String
        let branch: String
        let head: ForgeRepository
        let upstream: ForgeRepository?
        fileprivate let tracking: ForgeRepository?
        var targets: [ForgeRepository] { [head, upstream, tracking].compactMap { $0 } }

        // Git distinguishes canonically equivalent ref names. Swift String dictionary keys don't.
        fileprivate var branchKey: String { Data(branch.utf8).base64EncodedString() }
        fileprivate let remotes: Remotes
        fileprivate let generation: UUID
    }

    fileprivate struct Remotes: Equatable, Sendable {
        let head: String
        let fetch: String?
        let upstream: String?
    }

    private static let git = BoundedLocalGitCommandRunner(maxOutputBytes: 16 * 1024)

    static func source(repoRoot: String, branch: String) async throws -> Source {
        let remotes = try await localRemotes(root: repoRoot, branch: branch)
        try Task.checkCancellation()
        let profiles = SourceControlProfiles.shared
        let head = try profiles.resolve(remote: remotes.head)
        // A mirror without a matching connection cannot contribute a target.
        func alternate(_ remote: String?) -> ForgeRepository? {
            guard let remote, let target = try? profiles.resolve(remote: remote),
                target.profile == head.profile, target != head
            else { return nil }
            return target
        }
        let fetch = alternate(remotes.fetch)
        let upstream = alternate(remotes.upstream) ?? fetch
        return Source(
            root: repoRoot, branch: branch, head: head, upstream: upstream, tracking: fetch == upstream ? nil : fetch,
            remotes: remotes, generation: profiles.generation
        )
    }

    static func pullRequest(
        repoRoot: String, branch: String, intent: ForgeIntent
    ) async throws -> ForgePullRequestMatch? {
        let source = try await source(repoRoot: repoRoot, branch: branch)
        return try await pullRequest(source: source, intent: intent)
    }

    static func pullRequest(source: Source, intent: ForgeIntent) async throws -> ForgePullRequestMatch? {
        let targets = source.targets
        let head = source.head.slug.split(separator: "/")
        guard head.count == 2 else { throw ForgeDiscoveryError.invalidResponse }
        let upstream = (source.upstream ?? source.head).slug.split(separator: "/")
        let tracking = (source.tracking ?? source.head).slug.split(separator: "/")
        guard upstream.count == 2, tracking.count == 2 else { throw ForgeDiscoveryError.invalidResponse }
        let variables = try JSONEncoder().encode(
            DiscoveryVariables(
                owner: String(head[0]), repo: String(head[1]),
                upstreamOwner: String(upstream[0]), upstreamRepo: String(upstream[1]),
                trackingOwner: String(tracking[0]), trackingRepo: String(tracking[1]),
                includeUpstream: source.upstream != nil, includeTracking: source.tracking != nil, branch: source.branch
            ))
        let response = try await ForgeClient.shared.requestWithIdentity(
            source.head.profile,
            request: .graphQL(
                document: pullRequestQuery, variables: variables,
                resourceKey: "pull-discovery:\(targets.map(\.slug).joined(separator: ":")):\(source.branchKey)",
                minimumAge: intent == .automatic ? 300 : 10
            ),
            intent: intent
        )
        try await validate(source, credentialGeneration: response.credentialGeneration)
        return try matchPullRequest(in: response.data, source: source, credentialGeneration: response.credentialGeneration)
    }

    private static func matchPullRequest(in data: Data, source: Source, credentialGeneration: UUID) throws -> ForgePullRequestMatch? {
        let targets = source.targets
        let discovery = try JSONDecoder().decode(DiscoveryResponse.self, from: data)
        guard discovery.errors?.isEmpty != false, let repositories = discovery.data else {
            throw ForgeDiscoveryError.invalidResponse
        }
        let results = [repositories.head, repositories.upstream, repositories.tracking]
        var matches: [ForgePullRequestMatch] = []
        for (target, repository) in zip(targets, results) {
            guard let repository,
                repository.nameWithOwner.caseInsensitiveCompare(target.slug) == .orderedSame,
                !repository.pullRequests.pageInfo.hasNextPage
            else { throw ForgeDiscoveryError.ambiguousPullRequest }
            for pull in repository.pullRequests.nodes.compactMap({ $0 }) {
                guard pull.headRefName.utf8.elementsEqual(source.branch.utf8),
                    pull.headRepository?.nameWithOwner.caseInsensitiveCompare(source.head.slug) == .orderedSame
                else { continue }
                guard pull.number > 0,
                    let url = validatedURL(
                        pull.url, repository: target, suffix: "/pull/\(pull.number)"
                    )
                else { throw ForgeDiscoveryError.invalidResponse }
                let state: PullRequestInfo.State
                if pull.isDraft {
                    state = .draft
                } else if pull.reviewDecision == "REVIEW_REQUIRED" || pull.reviewDecision == "CHANGES_REQUESTED" {
                    state = .inReview
                } else {
                    state = .open
                }
                matches.append(
                    ForgePullRequestMatch(
                        target: target, head: source.head, headBranch: source.branch,
                        info: PullRequestInfo(number: pull.number, url: url, state: state),
                        credentialGeneration: credentialGeneration
                    ))
            }
        }
        guard matches.count <= 1 else { throw ForgeDiscoveryError.ambiguousPullRequest }
        return matches.first
    }

    static func latestWorkflow(
        source: Source, intent: ForgeIntent
    ) async throws -> (status: CIStatusInfo?, credentialGeneration: UUID) {
        let target = source.head
        let response = try await ForgeClient.shared.requestWithIdentity(
            target.profile,
            request: .rest(
                path: "/repos/\(target.slug)/actions/runs",
                query: [
                    URLQueryItem(name: "branch", value: source.branch),
                    URLQueryItem(name: "per_page", value: "1"),
                ],
                resourceKey: "branch-workflow:\(target.slug):\(source.branchKey)",
                minimumAge: intent == .automatic ? 300 : 10, optionalDetail: true
            ),
            intent: intent
        )
        try await validate(source, credentialGeneration: response.credentialGeneration)
        let workflows = try JSONDecoder().decode(ForgeWorkflowResponse.self, from: response.data)
        guard let run = workflows.workflowRuns.first, run.id > 0,
            run.headBranch?.utf8.elementsEqual(source.branch.utf8) == true,
            run.headRepository?.fullName.caseInsensitiveCompare(target.slug) == .orderedSame,
            let url = validatedURL(run.htmlURL, repository: target, suffix: "/actions/runs/\(run.id)")
        else { return (nil, response.credentialGeneration) }
        let status = CIStatusInfo(
            status: run.status.lowercased(), conclusion: run.conclusion?.lowercased(), url: url,
            runDatabaseID: run.id, workflowName: run.name
        )
        return (status, response.credentialGeneration)
    }

    private static func validate(_ source: Source, credentialGeneration: UUID) async throws {
        let currentRemotes = try await localRemotes(root: source.root, branch: source.branch)
        let currentCredential = await ForgeClient.shared.currentCredentialGeneration(for: source.head.profile)
        let profiles = SourceControlProfiles.shared
        try Task.checkCancellation()
        guard currentCredential == credentialGeneration, currentRemotes == source.remotes,
            profiles.generation == source.generation,
            profiles.isCurrent(source.head.profile)
        else { throw ForgeDiscoveryError.sourceChanged }
    }

    private static func validatedURL(_ raw: String, repository: ForgeRepository, suffix: String) -> URL? {
        guard let components = URLComponents(string: raw),
            let destination = URLComponents(string: "https://\(repository.profile.host)"),
            components.scheme == "https",
            components.host?.lowercased() == destination.host?.lowercased(),
            (components.port ?? 443) == (destination.port ?? 443),
            components.user == nil, components.password == nil,
            components.query == nil, components.fragment == nil,
            components.percentEncodedPath.caseInsensitiveCompare("/\(repository.slug)\(suffix)") == .orderedSame
        else { return nil }
        return components.url
    }

    private static func localRemotes(root: String, branch: String) async throws -> Remotes {
        guard let head = try await gitValue(["symbolic-ref", "--quiet", "HEAD"], root: root),
            head.utf8.elementsEqual("refs/heads/\(branch)".utf8)
        else { throw ForgeDiscoveryError.sourceChanged }

        let (push, tracking) = try await branchRemotes(root: root, branch: branch)
        let defaultPush = try await gitValue(["config", "--get", "remote.pushDefault"], root: root)
        let selected = push ?? defaultPush ?? tracking ?? "origin"
        guard selected != ".",
            let remote = try await gitValue(
                ["remote", "get-url", "--push", "--all", "--", selected], root: root, missingExit: 2
            )
        else { throw ForgeDiscoveryError.noRemote }

        // The fetch and push URLs can name different repositories even
        // when both use origin. A separate tracking remote wins over origin.
        let fetchName = tracking.flatMap { $0 != "." ? $0 : nil } ?? selected
        let fetch = try await gitValue(
            ["remote", "get-url", "--", fetchName], root: root, missingExit: 2
        )
        let upstream =
            if fetchName != "upstream" {
                try await gitValue(["remote", "get-url", "--", "upstream"], root: root, missingExit: 2)
            } else {
                nil as String?
            }
        return Remotes(head: remote, fetch: fetch, upstream: upstream)
    }

    private static func branchRemotes(root: String, branch: String) async throws -> (push: String?, tracking: String?) {
        if branch.utf8.allSatisfy({ $0 < 128 }) {
            let push = try await gitValue(["config", "--get", "branch.\(branch).pushRemote"], root: root)
            let tracking = try await gitValue(["config", "--get", "branch.\(branch).remote"], root: root)
            return (push, tracking)
        }
        // Process decomposes Unicode arguments on macOS. Compare the original config key bytes instead.
        let result = await git.run(
            arguments: ["config", "--null", "--get-regexp", #"^branch\..*\.(pushremote|remote)$"#],
            inDirectory: URL(fileURLWithPath: root))
        try Task.checkCancellation()
        if result == .nonZeroExit(1) { return (nil, nil) }
        guard let data = result.completeData, data.last == 0 else { throw ForgeDiscoveryError.noRemote }
        var push: String?
        var tracking: String?
        for record in data.dropLast().split(separator: 0, omittingEmptySubsequences: false) {
            guard let separator = record.firstIndex(of: 0x0A) else { throw ForgeDiscoveryError.noRemote }
            let key = record[..<separator]
            let isPush = key.elementsEqual("branch.\(branch).pushremote".utf8)
            guard isPush || key.elementsEqual("branch.\(branch).remote".utf8) else { continue }
            guard let value = String(data: record[(separator + 1)...], encoding: .utf8),
                !value.isEmpty, !value.utf8.contains(0x0A)
            else { throw ForgeDiscoveryError.noRemote }
            if isPush { push = value } else { tracking = value }
        }
        return (push, tracking)
    }

    private static func gitValue(
        _ arguments: [String], root: String, missingExit: Int32 = 1
    ) async throws -> String? {
        // A decomposed remote name could select a different repository.
        if let name = arguments.last,
            !name.utf8.elementsEqual(String(cString: FileManager.default.fileSystemRepresentation(withPath: name)).utf8)
        {
            throw ForgeDiscoveryError.noRemote
        }
        let result = await git.run(arguments: arguments, inDirectory: URL(fileURLWithPath: root))
        try Task.checkCancellation()
        if result == .nonZeroExit(missingExit) { return nil }
        guard let data = result.completeData, data.last == 0x0A,
            let line = String(data: data.dropLast(), encoding: .utf8),
            !line.isEmpty, !line.utf8.contains(0x0A), !line.utf8.contains(0)
        else { throw ForgeDiscoveryError.noRemote }
        return line
    }
}
