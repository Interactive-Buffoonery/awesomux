import Foundation

struct PullRequestReader: Sendable {
    let repository: ForgeRepository
    let number: Int

    struct Result<Value: Sendable>: Sendable {
        let value: Value
        let credentialGeneration: UUID
    }

    struct Cursors: Equatable, Sendable {
        var comments: String?
        var threads: String?
        var reviews: String?
        var hasMore: Bool { comments != nil || threads != nil || reviews != nil }
    }

    struct DiscussionPage: Sendable {
        let discussion: PullRequestDiscussion
        let cursors: Cursors
    }

    struct ChecksPage: Sendable {
        let checks: [PullRequestCheck]
        let cursor: String?
    }

    @MainActor private static var unsupportedSummaries: Set<SourceControlProfile> = []
    @MainActor private static var unsupportedChecks: Set<SourceControlProfile> = []
    @MainActor private static var unsupportedDiscussions: Set<SourceControlProfile> = []

    @MainActor
    func summary(includeBody: Bool, intent: ForgeIntent) async throws -> Result<PullRequestSummary> {
        if !Self.unsupportedSummaries.contains(repository.profile) {
            do {
                let fields = """
                    id number title url author { login } baseRefName headRefName baseRefOid headRefOid
                    state reviewDecision mergeStateStatus viewerCanUpdate isDraft updatedAt changedFiles
                    commits(last: 1) { nodes { commit { oid statusCheckRollup { state } } } }
                    \(includeBody ? "body" : "")
                    """
                let result: Result<(GraphSummary, String)> = try await graphQL(fields, key: includeBody ? "full" : "probe", intent: intent)
                return try map(result) { try $0.0.summary(repository: repository, repositoryID: $0.1, number: number) }
            } catch ForgeError.unsupported {
                Self.unsupportedSummaries.insert(repository.profile)
            }
        }
        let result: Result<RESTSummary> = try await rest("/pulls/\(number)", intent: intent)
        return try map(result) { try $0.summary(repository: repository, number: number) }
    }

    @MainActor
    func discussion(id: String, cursors: Cursors?, intent: ForgeIntent) async throws -> Result<DiscussionPage> {
        if !Self.unsupportedDiscussions.contains(repository.profile) {
            do {
                return try await graphDiscussion(id: id, cursors: cursors, intent: intent)
            } catch ForgeError.unsupported {
                Self.unsupportedDiscussions.insert(repository.profile)
                if cursors != nil { throw ForgeError.unsupported }
            }
        }
        let page = cursors?.comments.flatMap(Int.init) ?? 1
        let result: Result<[RESTComment]> = try await rest(
            "/issues/\(number)/comments", query: pageQuery(page), intent: intent
        )
        return map(result) {
            DiscussionPage(
                discussion: PullRequestDiscussion(comments: $0.map(\.comment), reviewThreadsAvailable: false),
                cursors: Cursors(comments: nextPage(page, count: $0.count))
            )
        }
    }

    @MainActor
    private func graphDiscussion(id: String, cursors: Cursors?, intent: ForgeIntent) async throws -> Result<DiscussionPage> {
        var fields = "id"
        var declarations = ""
        var arguments: [String: String] = [:]
        func connection(_ field: String, cursor: String?, limit: Int, selection: String) {
            guard cursors == nil || cursor != nil else { return }
            let before: String
            if let cursor {
                declarations += ", $\(field): String"
                arguments[field] = cursor
                before = ", before: $\(field)"
            } else {
                before = ""
            }
            fields += """
                 \(field)(last: \(limit)\(before)) {
                     nodes { \(selection) }
                     pageInfo { hasPreviousPage startCursor }
                 }
                """
        }
        connection("comments", cursor: cursors?.comments, limit: 10, selection: Self.commentFields)
        connection(
            "reviews", cursor: cursors?.reviews, limit: 10,
            selection: """
                \(Self.commentFields) state commit { oid }
                """)
        connection(
            "reviewThreads", cursor: cursors?.threads, limit: 5,
            selection: """
                id path diffSide startDiffSide line startLine originalLine originalStartLine
                isOutdated isResolved viewerCanReply viewerCanResolve viewerCanUnresolve
                comments(first: 5) {
                    nodes { \(Self.threadCommentFields) }
                    pageInfo { hasNextPage endCursor }
                }
                """)
        let result: Result<(GraphDiscussion, String)> = try await graphQL(
            fields, key: "discussion", intent: intent, declarations: declarations,
            arguments: arguments
        )
        return try map(result) {
            guard $0.0.id == id else { throw ForgeError.notFound }
            return $0.0.page
        }
    }

    func threadComments(prID: String, threadID: String, after: String, intent: ForgeIntent) async throws
        -> Result<([PullRequestComment], String?)>
    {
        let document = """
            query ThreadComments($id: ID!, $cursor: String!) {
                rateLimit { cost }
                node(id: $id) {
                    ... on PullRequestReviewThread {
                        id pullRequest { id number repository { nameWithOwner } }
                        comments(first: 10, after: $cursor) {
                            nodes { \(Self.threadCommentFields) }
                            pageInfo { hasNextPage endCursor }
                        }
                    }
                }
            }
            """
        struct Response: Decodable, Sendable { let node: GraphThreadPage? }
        let result: Result<Response> = try await requestGraph(
            document, key: "thread", arguments: ["id": threadID, "cursor": after], intent: intent
        )
        return try map(result) {
            guard let node = $0.node, node.id == threadID, node.pullRequest.id == prID,
                node.pullRequest.number == number,
                node.pullRequest.repository.nameWithOwner.lowercased() == repository.slug
            else {
                throw ForgeError.notFound
            }
            return (node.comments.values.map(\.comment), node.comments.cursor)
        }
    }

    @MainActor
    func checks(id: String, head: String, cursor: String?, intent: ForgeIntent) async throws -> Result<ChecksPage> {
        if !Self.unsupportedSummaries.contains(repository.profile),
            !Self.unsupportedChecks.contains(repository.profile)
        {
            do {
                let after = cursor == nil ? "" : ", after: $cursor"
                let fields = """
                    id headRefOid commits(last: 1) {
                        nodes { commit { oid statusCheckRollup { state contexts(first: 20\(after)) {
                            nodes {
                                __typename
                                ... on CheckRun { id name status conclusion detailsUrl }
                                ... on StatusContext { id context state targetUrl }
                            }
                            pageInfo { hasNextPage endCursor }
                        } } } }
                    }
                    """
                let result: Result<(GraphChecks, String)> = try await graphQL(
                    fields, key: "checks", intent: intent,
                    declarations: cursor == nil ? "" : ", $cursor: String",
                    arguments: cursor.map { ["cursor": $0] } ?? [:]
                )
                return try map(result) {
                    guard $0.0.id == id, $0.0.headRefOid == head else { throw ForgeError.notFound }
                    let commit = $0.0.commits.values.last?.commit
                    let contexts = commit?.oid == head ? commit?.statusCheckRollup?.contexts : nil
                    return ChecksPage(
                        checks: contexts?.values.compactMap { $0.check(head: head) } ?? [],
                        cursor: contexts?.cursor
                    )
                }
            } catch ForgeError.unsupported {
                Self.unsupportedChecks.insert(repository.profile)
                if cursor != nil { throw ForgeError.unsupported }
            }
        }
        return try await restChecks(head: head, cursor: cursor, intent: intent)
    }

    @MainActor
    private func restChecks(head: String, cursor: String?, intent: ForgeIntent) async throws -> Result<ChecksPage> {
        guard head.count == 40 || head.count == 64,
            head.utf8.allSatisfy({
                (48...57).contains($0) || (97...102).contains($0)
            })
        else { throw ForgeError.invalidRequest }
        if let cursor, cursor.hasPrefix("statuses:") {
            guard let page = Int(cursor.dropFirst("statuses:".count)), (1...10).contains(page) else {
                throw ForgeError.invalidRequest
            }
            return try await statusContexts(head: head, page: page, intent: intent)
        }
        let page = cursor.flatMap(Int.init) ?? 1
        let result: Result<RESTChecks>
        do {
            result = try await rest(
                "/commits/\(head)/check-runs", query: pageQuery(page), intent: intent
            )
        } catch ForgeError.unsupported {
            return try await statusContexts(head: head, page: 1, intent: intent)
        }
        if page == 1, result.value.checkRuns.isEmpty {
            return try await statusContexts(head: head, page: 1, intent: intent)
        }
        return map(result) {
            ChecksPage(
                checks: $0.checkRuns.map { $0.check(head: head) },
                cursor: nextPage(page, count: $0.checkRuns.count) ?? "statuses:1"
            )
        }
    }

    private func statusContexts(head: String, page: Int, intent: ForgeIntent) async throws -> Result<ChecksPage> {
        let result: Result<[RESTStatusContext]> = try await rest(
            "/commits/\(head)/statuses", query: pageQuery(page), intent: intent
        )
        return map(result) {
            var seen: Set<String> = []
            return ChecksPage(
                checks: $0.filter { seen.insert($0.context).inserted }.map { $0.check(head: head) },
                cursor: nextPage(page, count: $0.count).map { "statuses:\($0)" }
            )
        }
    }

    static let commentFields = "id databaseId author { login } body url createdAt viewerCanUpdate"
    static let threadCommentFields = """
        \(commentFields) replyTo { id } commit { oid } originalCommit { oid }
        """
}

extension PullRequestReader {
    private func map<A, B>(_ result: Result<A>, _ transform: (A) throws -> B) rethrows -> Result<B> {
        Result<B>(value: try transform(result.value), credentialGeneration: result.credentialGeneration)
    }

    private func rest<Value: Decodable & Sendable>(
        _ path: String, query: [URLQueryItem] = [], intent: ForgeIntent
    ) async throws -> Result<Value> {
        let response = try await ForgeClient.shared.requestWithIdentity(
            repository.profile,
            request: .rest(
                path: "/repos/\(repository.slug)\(path)", query: query,
                resourceKey: "\(repository.slug)\(path)\(query)", minimumAge: 10, optionalDetail: path != "/pulls/\(number)"),
            intent: intent
        )
        return Result(
            value: try JSONDecoder().decode(Value.self, from: response.data),
            credentialGeneration: response.credentialGeneration)
    }

    private func graphQL<Value: Decodable & Sendable>(
        _ fields: String, key: String, intent: ForgeIntent,
        declarations: String = "", arguments: [String: String] = [:]
    ) async throws -> Result<(Value, String)> {
        let slug = repository.slug.split(separator: "/")
        guard slug.count == 2, number > 0, number <= Int(Int32.max) else { throw ForgeError.invalidRequest }
        let document = """
            query PullRequest($owner: String!, $name: String!, $number: Int!\(declarations)) {
                rateLimit { cost }
                repository(owner: $owner, name: $name) {
                    id nameWithOwner
                    pullRequest(number: $number) { \(fields) }
                }
            }
            """
        var variables: [String: Any] = arguments
        variables["owner"] = String(slug[0])
        variables["name"] = String(slug[1])
        variables["number"] = number
        let result: Result<GraphRepository<Value>> = try await requestGraph(
            document, key: key, arguments: variables, intent: intent
        )
        return try map(result) {
            guard let repository = $0.repository,
                repository.nameWithOwner.lowercased() == self.repository.slug,
                let value = repository.pullRequest
            else { throw ForgeError.notFound }
            return (value, repository.id)
        }
    }

    private func requestGraph<Value: Decodable & Sendable>(
        _ document: String, key: String, arguments: [String: Any], intent: ForgeIntent
    ) async throws -> Result<Value> {
        let variables = try JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])
        let response: (data: Data, credentialGeneration: UUID)
        do {
            response = try await ForgeClient.shared.requestWithIdentity(
                repository.profile,
                request: .graphQL(
                    document: document, variables: variables,
                    resourceKey: "\(repository.slug)#\(number)/\(key)", minimumAge: 10, optionalDetail: key != "full" && key != "probe"),
                intent: intent
            )
        } catch ForgeError.notFound {
            // An HTTP-level 404 is for the GraphQL endpoint itself. Missing PRs
            // reported inside a GraphQL response still fail as missing resources.
            throw ForgeError.unsupported
        }
        let envelope = try JSONDecoder().decode(GraphEnvelope<Value>.self, from: response.data)
        if let errors = envelope.errors, !errors.isEmpty {
            if errors.allSatisfy(\.unsupported) { throw ForgeError.unsupported }
            if errors.contains(where: { $0.type == "FORBIDDEN" }) { throw ForgeError.forbidden }
            if errors.contains(where: { $0.type == "NOT_FOUND" }) { throw ForgeError.notFound }
            throw ForgeError.transportFailure
        }
        guard let value = envelope.data else { throw ForgeError.transportFailure }
        return Result(value: value, credentialGeneration: response.credentialGeneration)
    }

    private func pageQuery(_ page: Int) -> [URLQueryItem] {
        [URLQueryItem(name: "per_page", value: "20"), URLQueryItem(name: "page", value: String(page))]
    }

    private func nextPage(_ page: Int, count: Int) -> String? {
        count == 20 && page < 10 ? String(page + 1) : nil
    }
}
