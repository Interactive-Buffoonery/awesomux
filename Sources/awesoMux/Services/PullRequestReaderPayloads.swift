import Foundation

struct GraphEnvelope<Value: Decodable & Sendable>: Decodable, Sendable {
    struct Extensions: Decodable, Sendable { let code: String? }

    struct Failure: Decodable, Sendable {
        let type: String?
        let extensions: Extensions?

        var unsupported: Bool {
            guard let code = extensions?.code else { return false }
            return ["undefinedField", "undefinedType", "argumentNotAccepted"].contains(code)
        }
    }

    let data: Value?
    let errors: [Failure]?
}

struct GraphRepository<Value: Decodable & Sendable>: Decodable, Sendable {
    struct Repository: Decodable, Sendable {
        let id: String
        let nameWithOwner: String
        let pullRequest: Value?
    }

    let repository: Repository?
}

struct GraphPage<Value: Decodable & Sendable>: Decodable, Sendable {
    struct Info: Decodable, Sendable {
        let hasNextPage: Bool?
        let endCursor: String?
        let hasPreviousPage: Bool?
        let startCursor: String?
    }

    let nodes: [Value?]?
    let pageInfo: Info?
    var values: [Value] { nodes?.compactMap { $0 } ?? [] }
    var cursor: String? { pageInfo?.hasNextPage == true ? pageInfo?.endCursor : nil }
    var previous: String? { pageInfo?.hasPreviousPage == true ? pageInfo?.startCursor : nil }
}

struct GraphActor: Decodable, Sendable { let login: String }
struct GraphID: Decodable, Sendable { let id: String }
struct GraphOID: Decodable, Sendable { let oid: String }

struct GraphCheck: Decodable, Sendable {
    let id: String?
    let name: String?
    let status: String?
    let conclusion: String?
    let detailsUrl: String?
    let context: String?
    let state: String?
    let targetUrl: String?

    func check(head: String) -> PullRequestCheck? {
        guard let id, let name = name ?? context, let status = status ?? state else { return nil }
        return PullRequestCheck(
            id: id, name: name, status: status, conclusion: conclusion,
            url: safePullRequestLink(detailsUrl ?? targetUrl), headOID: head)
    }
}

struct GraphCommit: Decodable, Sendable {
    struct Rollup: Decodable, Sendable {
        let state: String?
        let contexts: GraphPage<GraphCheck>?
    }

    struct Node: Decodable, Sendable { let commit: GraphCommit }

    let oid: String
    let statusCheckRollup: Rollup?
}

struct GraphSummary: Decodable, Sendable {
    let id: String
    let number: Int
    let title: String
    let body: String?
    let url: String
    let author: GraphActor?
    let baseRefName: String
    let headRefName: String
    let baseRefOid: String
    let headRefOid: String
    let state: String
    let reviewDecision: String?
    let mergeStateStatus: String?
    let viewerCanUpdate: Bool
    let changedFiles: Int?
    let isDraft: Bool
    let updatedAt: String
    let commits: GraphPage<GraphCommit.Node>

    func summary(repository: ForgeRepository, repositoryID: String, number: Int) throws -> PullRequestSummary {
        guard self.number == number, let url = pullRequestURL(url, repository: repository, number: number),
            let state = PullRequestSummary.State(rawValue: state)
        else { throw ForgeError.invalidRequest }
        let commit = commits.values.last?.commit
        return PullRequestSummary(
            id: id, repositoryID: repositoryID, number: number, title: title, body: body, url: url,
            author: author?.login, baseRef: baseRefName, headRef: headRefName, baseOID: baseRefOid,
            headOID: headRefOid, state: state, reviewDecision: reviewDecision, mergeState: mergeStateStatus,
            viewerCanUpdate: viewerCanUpdate, changedFiles: changedFiles, isDraft: isDraft,
            checkStatus: commit?.oid == headRefOid ? commit?.statusCheckRollup?.state : nil,
            activityMarker: updatedAt
        )
    }
}

struct GraphChecks: Decodable, Sendable {
    let id: String
    let headRefOid: String
    let commits: GraphPage<GraphCommit.Node>
}

struct GraphComment: Decodable, Sendable {
    let id: String
    let databaseId: Int?
    let author: GraphActor?
    let body: String
    let url: String?
    let createdAt: String
    let viewerCanUpdate: Bool?
    let replyTo: GraphID?
    let state: String?
    let commit: GraphOID?
    let originalCommit: GraphOID?

    var comment: PullRequestComment {
        PullRequestComment(
            id: id, databaseID: databaseId, author: author?.login, body: body,
            url: safePullRequestLink(url), createdAt: createdAt,
            viewerCanUpdate: viewerCanUpdate, replyToID: replyTo?.id)
    }

    var review: PullRequestReview? {
        guard let state, state != "PENDING" else { return nil }
        return PullRequestReview(id: id, comment: comment, state: state, commitOID: commit?.oid)
    }
}

struct GraphThread: Decodable, Sendable {
    let id: String
    let path: String
    let diffSide: String
    let startDiffSide: String?
    let line: Int?
    let startLine: Int?
    let originalLine: Int?
    let originalStartLine: Int?
    let isOutdated: Bool
    let isResolved: Bool
    let viewerCanReply: Bool?
    let viewerCanResolve: Bool
    let viewerCanUnresolve: Bool
    let comments: GraphPage<GraphComment>

    var thread: PullRequestReviewThread {
        let root = comments.values.first { $0.replyTo == nil }
        return PullRequestReviewThread(
            id: id, path: path, diffSide: diffSide, startDiffSide: startDiffSide,
            line: line, startLine: startLine, originalLine: originalLine, originalStartLine: originalStartLine,
            originalCommitOID: root?.originalCommit?.oid, commitOID: root?.commit?.oid,
            isOutdated: isOutdated, isResolved: isResolved, viewerCanReply: viewerCanReply == true,
            viewerCanResolve: viewerCanResolve, viewerCanUnresolve: viewerCanUnresolve,
            comments: comments.values.map(\.comment), commentCursor: comments.cursor
        )
    }
}

struct GraphThreadPage: Decodable, Sendable {
    struct Repository: Decodable, Sendable { let nameWithOwner: String }

    struct Target: Decodable, Sendable {
        let id: String
        let number: Int
        let repository: Repository
    }

    let id: String
    let pullRequest: Target
    let comments: GraphPage<GraphComment>
}

struct GraphDiscussion: Decodable, Sendable {
    let id: String
    let comments: GraphPage<GraphComment>?
    let reviews: GraphPage<GraphComment>?
    let reviewThreads: GraphPage<GraphThread>?

    var page: PullRequestReader.DiscussionPage {
        PullRequestReader.DiscussionPage(
            discussion: PullRequestDiscussion(
                comments: comments?.values.map(\.comment) ?? [],
                threads: reviewThreads?.values.map(\.thread) ?? [],
                reviews: reviews?.values.compactMap(\.review) ?? []
            ),
            cursors: PullRequestReader.Cursors(
                comments: comments?.previous, threads: reviewThreads?.previous, reviews: reviews?.previous
            )
        )
    }
}

struct RESTRefRepository: Decodable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case nodeID = "node_id"
        case fullName = "full_name"
    }

    let nodeID: String
    let fullName: String
}

struct RESTRef: Decodable, Sendable {
    let ref: String
    let sha: String
    let repo: RESTRefRepository?
}

struct RESTSummary: Decodable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case nodeID = "node_id"
        case number
        case title
        case body
        case htmlURL = "html_url"
        case user
        case base
        case head
        case state
        case merged
        case changedFiles = "changed_files"
        case draft
        case mergeableState = "mergeable_state"
        case updatedAt = "updated_at"
    }

    let nodeID: String
    let number: Int
    let title: String
    let body: String?
    let htmlURL: String
    let user: GraphActor?
    let base: RESTRef
    let head: RESTRef
    let state: String
    let merged: Bool
    let changedFiles: Int?
    let draft: Bool?
    let mergeableState: String?
    let updatedAt: String

    func summary(repository: ForgeRepository, number: Int) throws -> PullRequestSummary {
        guard self.number == number, let baseRepository = base.repo,
            baseRepository.fullName.lowercased() == repository.slug,
            let url = pullRequestURL(htmlURL, repository: repository, number: number),
            let state = merged ? .merged : PullRequestSummary.State(rawValue: state.uppercased())
        else { throw ForgeError.invalidRequest }
        return PullRequestSummary(
            id: nodeID, repositoryID: baseRepository.nodeID, number: number, title: title,
            body: body ?? "", url: url, author: user?.login, baseRef: base.ref, headRef: head.ref,
            baseOID: base.sha, headOID: head.sha, state: state, reviewDecision: nil,
            mergeState: mergeableState?.uppercased(), viewerCanUpdate: nil, changedFiles: changedFiles, isDraft: draft == true,
            checkStatus: nil, activityMarker: updatedAt
        )
    }
}

struct RESTComment: Decodable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case id
        case nodeID = "node_id"
        case user
        case body
        case htmlURL = "html_url"
        case createdAt = "created_at"
    }

    let id: Int
    let nodeID: String
    let user: GraphActor?
    let body: String?
    let htmlURL: String?
    let createdAt: String

    var comment: PullRequestComment {
        PullRequestComment(
            id: nodeID, databaseID: id, author: user?.login, body: body ?? "",
            url: safePullRequestLink(htmlURL), createdAt: createdAt,
            viewerCanUpdate: nil, replyToID: nil)
    }
}

struct RESTCheck: Decodable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case nodeID = "node_id"
        case name
        case status
        case conclusion
        case detailsURL = "details_url"
    }

    let nodeID: String
    let name: String
    let status: String
    let conclusion: String?
    let detailsURL: String?

    func check(head: String) -> PullRequestCheck {
        PullRequestCheck(
            id: nodeID, name: name, status: status.uppercased(),
            conclusion: conclusion?.uppercased(),
            url: safePullRequestLink(detailsURL), headOID: head)
    }
}

struct RESTChecks: Decodable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case checkRuns = "check_runs"
    }

    let checkRuns: [RESTCheck]
}

private func pullRequestURL(_ raw: String, repository: ForgeRepository, number: Int) -> URL? {
    guard let url = safePullRequestLink(raw), let authority = URL(string: "https://\(repository.profile.host)"),
        url.scheme?.lowercased() == "https", url.host?.lowercased() == authority.host?.lowercased(),
        url.port == authority.port, url.path.lowercased() == "/\(repository.slug)/pull/\(number)"
    else { return nil }
    return url
}

private func safePullRequestLink(_ raw: String?) -> URL? {
    guard let raw, let url = URL(string: raw),
        let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
        url.host != nil, url.user == nil, url.password == nil
    else { return nil }
    return url
}

struct RESTStatusContext: Decodable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case context
        case state
        case targetURL = "target_url"
    }

    let context: String
    let state: String
    let targetURL: String?

    func check(head: String) -> PullRequestCheck {
        PullRequestCheck(
            id: "status:\(context)", name: context, status: state.uppercased(),
            conclusion: nil, url: safePullRequestLink(targetURL), headOID: head)
    }
}
