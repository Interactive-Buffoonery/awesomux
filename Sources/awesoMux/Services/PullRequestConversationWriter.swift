import AwesoMuxCore
import Foundation

enum PullRequestConversationAction: Sendable {
    case editDescription(original: String, replacement: String)
    case comment(body: String)
    case reply(thread: PullRequestReviewThread, body: String)
    case setThreadResolved(thread: PullRequestReviewThread, resolved: Bool)

    fileprivate var thread: PullRequestReviewThread? {
        switch self {
        case .reply(let thread, _), .setThreadResolved(let thread, _): thread
        default: nil
        }
    }

    fileprivate var key: String {
        switch self {
        case .editDescription: "description"
        case .comment: "comment"
        case .reply: "reply"
        case .setThreadResolved: "thread-state"
        }
    }

    fileprivate func validateDraft() throws {
        let body: String
        let allowsEmpty: Bool
        switch self {
        case .editDescription(_, let replacement):
            body = replacement
            allowsEmpty = true
        case .comment(let comment), .reply(_, let comment):
            body = comment
            allowsEmpty = false
        case .setThreadResolved:
            return
        }
        guard body.utf8.count <= 65_536,
            allowsEmpty || !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw PullRequestWriteError.invalidDraft }
    }
}

enum PullRequestConversationUpdate: Sendable {
    case description(String)
    case comment(PullRequestComment)
    case reply(threadID: String, comment: PullRequestComment)
    case thread(threadID: String, resolved: Bool, viewerCanResolve: Bool, viewerCanUnresolve: Bool)
}

enum PullRequestConversationOutcome: Sendable {
    case applied(PullRequestConversationUpdate)
    case bodyConflict(current: String, draft: String)
    case possibleMatch(URL)
    case unconfirmed
}

struct PreparedPullRequestConversationWrite: Sendable {
    fileprivate let id: UUID
    fileprivate let target: PullRequestWriteTarget
    fileprivate let action: PullRequestConversationAction
}

actor PullRequestConversationWriter {
    static let shared = PullRequestConversationWriter()

    private struct Pending {
        let id: UUID
        let deadline: ContinuousClock.Instant
    }

    private var pending: [PullRequestWriteCollisionKey: Pending] = [:]
    private var inFlight: Set<PullRequestWriteCollisionKey> = []
    private var uncertain: [PullRequestWriteCollisionKey: PullRequestWriteTarget] = [:]

    func prepare(
        identity: PullRequestIdentity, summary: PullRequestSummary, credentialGeneration: UUID,
        action: PullRequestConversationAction
    ) async throws -> PreparedPullRequestConversationWrite {
        try action.validateDraft()
        let target = try await PullRequestWriteTarget(
            identity: identity, summary: summary, credentialGeneration: credentialGeneration
        )
        try await target.verifyCurrentCredential()
        guard uncertain[target.collisionKey] == nil else { throw PullRequestWriteError.unresolvedPreviousWrite }
        guard !inFlight.contains(target.collisionKey) else { throw PullRequestWriteError.alreadySubmitting }
        let now = ContinuousClock.now
        pending = pending.filter { $0.value.deadline > now }
        let id = UUID()
        pending[target.collisionKey] = Pending(id: id, deadline: now + .seconds(120))
        return PreparedPullRequestConversationWrite(id: id, target: target, action: action)
    }

    func acknowledgeUncertainResult(
        for identity: PullRequestIdentity, summary: PullRequestSummary, credentialGeneration: UUID
    ) async throws {
        let target = try await PullRequestWriteTarget(
            identity: identity, summary: summary, credentialGeneration: credentialGeneration
        )
        try await target.verifyCurrentCredential()
        let key = target.collisionKey
        guard let original = uncertain[key] else { return }
        guard original.repositoryID == target.repositoryID else {
            throw PullRequestWriteError.unresolvedPreviousWrite
        }
        guard inFlight.insert(key).inserted else { throw PullRequestWriteError.alreadySubmitting }
        defer { inFlight.remove(key) }

        // A different connection for this account can reconcile the same provider PR.
        // The fresh read verifies the viewer, repository and PR before clearing the block.
        _ = try await inspect(target, action: nil, reconcile: false)
        try await target.verifyCurrentCredential()
        uncertain.removeValue(forKey: key)
    }

    func submit(_ prepared: PreparedPullRequestConversationWrite) async throws -> PullRequestConversationOutcome {
        let target = prepared.target
        let action = prepared.action
        let key = target.collisionKey
        guard uncertain[key] == nil else { throw PullRequestWriteError.unresolvedPreviousWrite }
        guard !inFlight.contains(key) else { throw PullRequestWriteError.alreadySubmitting }
        guard let confirmation = pending[key], confirmation.id == prepared.id,
            confirmation.deadline > .now
        else { throw PullRequestWriteError.expiredConfirmation }

        pending.removeValue(forKey: key)
        inFlight.insert(key)
        defer { inFlight.remove(key) }

        try await target.verifyCurrentCredential()
        let before = try await inspect(target, action: action, reconcile: false)
        try target.verifyPullRequest(before.pull.target, requireRevision: true)
        if let prior = try checkAdmission(action, before: before) {
            try await target.verifyCurrentCredential()
            return prior
        }
        let request = try mutation(for: prepared)
        try Task.checkCancellation()
        let startedAt = Date()

        let outcome: PullRequestConversationOutcome
        do {
            let response = try await ForgeClient.shared.requestWithIdentity(
                target.profile, request: request, intent: .explicit,
                requiredCredentialGeneration: target.credentialGeneration
            )
            outcome = .applied(try mutationUpdate(response.data, prepared: prepared, before: before))
        } catch ForgeMutationDispatchError.verificationFailed {
            throw PullRequestWriteError.verificationFailed
        } catch ForgeError.forbidden {
            throw PullRequestWriteError.permission
        } catch ForgeError.unsupported {
            throw PullRequestWriteError.unsupported
        } catch ForgeError.notFound {
            throw PullRequestWriteError.targetChanged
        } catch ForgeError.authenticationRequired, ForgeError.profileChanged, ForgeError.accountMismatch {
            throw PullRequestWriteError.connectionChanged
        } catch ForgeError.invalidRequest {
            throw PullRequestWriteError.invalidDraft
        } catch ForgeError.paused(_, let until) {
            throw PullRequestWriteError.paused(until: until)
        } catch {
            uncertain[key] = target
            outcome = await reconcile(prepared, before: before, startedAt: startedAt)
            if case .applied = outcome { uncertain.removeValue(forKey: key) }
        }

        await invalidateReader(target, action: action)
        guard (try? await target.verifyCurrentCredential()) != nil else {
            uncertain[key] = target
            return .unconfirmed
        }
        return outcome
    }

    private func inspect(
        _ target: PullRequestWriteTarget, action: PullRequestConversationAction?, reconcile: Bool
    ) async throws -> Inspection {
        let includeBody = if case .editDescription? = action { true } else { false }
        let includeRoot = if case .reply? = action { true } else { false }
        let generalComments = if reconcile, case .comment? = action { true } else { false }
        let operation = action.map { (reconcile ? "/reconcile-" : "/prepare-") + $0.key } ?? "/acknowledge"
        let variables = try JSONSerialization.data(withJSONObject: [
            "pullID": target.pullRequestID, "threadID": action?.thread?.id ?? target.pullRequestID,
            "includeThread": action?.thread != nil, "includeBody": includeBody, "includeRoot": includeRoot,
            "generalComments": generalComments, "threadReplies": reconcile && includeRoot,
        ])
        let request = ForgeRequest.graphQL(
            document: Self.inspectionQuery, variables: variables,
            resourceKey: target.resource + operation
        )
        let response = try await ForgeClient.shared.requestWithIdentity(
            target.profile, request: request, intent: .explicit,
            requiredCredentialGeneration: target.credentialGeneration, fresh: true
        )
        let result: Inspection
        do {
            result = try decodeEnvelope(response.data)
        } catch is DecodingError {
            throw PullRequestWriteError.verificationFailed
        } catch AmbiguousMutation.outcome {
            throw PullRequestWriteError.verificationFailed
        }
        try target.verifyPullRequest(result.pull.target, requireRevision: false)
        if let thread = action?.thread {
            guard let checked = result.thread, checked.id == thread.id, checked.pullRequest.id == target.pullRequestID else {
                throw PullRequestWriteError.targetChanged
            }
        }
        return result
    }

    private func checkAdmission(
        _ action: PullRequestConversationAction, before: Inspection
    ) throws -> PullRequestConversationOutcome? {
        switch action {
        case .editDescription(let original, let replacement):
            guard before.pull.viewerCanUpdate else { throw PullRequestWriteError.permission }
            guard let body = before.pull.body else { throw PullRequestWriteError.verificationFailed }
            guard body.utf8.elementsEqual(original.utf8) else {
                return .bodyConflict(current: body, draft: replacement)
            }
            if body.utf8.elementsEqual(replacement.utf8) { return .applied(.description(body)) }
        case .comment:
            // Locked conversations require capabilities that this provider does not expose.
            guard !before.pull.locked else { throw PullRequestWriteError.permission }
        case .reply(let thread, _):
            guard before.thread?.viewerCanReply == true else { throw PullRequestWriteError.permission }
            guard let parent = thread.comments.first, parent.replyToID == nil,
                before.thread?.root?.nodes.first?.id == parent.id
            else { throw PullRequestWriteError.targetChanged }
        case .setThreadResolved(let thread, let resolved):
            guard let checked = before.thread else { throw PullRequestWriteError.targetChanged }
            if checked.isResolved == resolved { return .applied(checked.update) }
            guard checked.isResolved == thread.isResolved else { throw PullRequestWriteError.revisionChanged }
            guard resolved ? checked.viewerCanResolve : checked.viewerCanUnresolve else {
                throw PullRequestWriteError.permission
            }
        }
        return nil
    }

    private func mutation(for prepared: PreparedPullRequestConversationWrite) throws -> ForgeRequest {
        let id = prepared.id.uuidString
        let pullID = prepared.target.pullRequestID
        let operation: String
        let inputType: String
        let fields: String
        var input: [String: String] = ["clientMutationId": id]
        switch prepared.action {
        case .editDescription(_, let replacement):
            operation = "updatePullRequest"
            inputType = "UpdatePullRequestInput"
            fields = "pullRequest { id body }"
            input["pullRequestId"] = pullID
            input["body"] = replacement
        case .comment(let body):
            operation = "addComment"
            inputType = "AddCommentInput"
            fields = "subject { id } commentEdge { node { \(Self.commentFields) } }"
            input["subjectId"] = pullID
            input["body"] = body
        case .reply(let thread, let body):
            operation = "addPullRequestReviewThreadReply"
            inputType = "AddPullRequestReviewThreadReplyInput"
            fields = "comment { \(Self.reviewCommentFields) }"
            input["pullRequestReviewThreadId"] = thread.id
            input["body"] = body
        case .setThreadResolved(let thread, let resolved):
            operation = resolved ? "resolveReviewThread" : "unresolveReviewThread"
            inputType = resolved ? "ResolveReviewThreadInput" : "UnresolveReviewThreadInput"
            fields = "thread { id isResolved viewerCanResolve viewerCanUnresolve pullRequest { id } }"
            input["threadId"] = thread.id
        }

        return .graphQL(
            document: """
                mutation PullRequestConversationAction($input: \(inputType)!) {
                  result: \(operation)(input: $input) { clientMutationId \(fields) }
                }
                """,
            variables: try JSONSerialization.data(withJSONObject: ["input": input]), mutation: true,
            resourceKey: prepared.target.resource + "/write-" + prepared.action.key
        )
    }

    private func mutationUpdate(
        _ data: Data, prepared: PreparedPullRequestConversationWrite, before: Inspection
    ) throws -> PullRequestConversationUpdate {
        let envelope = try JSONDecoder().decode(Envelope<MutationResult>.self, from: data)
        // GraphQL can report field errors after the resolver applied the mutation.
        guard envelope.errors?.isEmpty != false,
            let result = envelope.data?.result, result.clientMutationId == prepared.id.uuidString
        else {
            throw AmbiguousMutation.outcome
        }
        let target = prepared.target
        switch prepared.action {
        case .editDescription(_, let replacement):
            guard let updated = result.pullRequest, updated.id == target.pullRequestID,
                updated.body.utf8.elementsEqual(replacement.utf8)
            else { throw AmbiguousMutation.outcome }
            return .description(updated.body)
        case .comment(let body):
            guard result.subject?.id == target.pullRequestID, let comment = result.commentEdge?.node,
                isSameComment(comment, body: body, target: target, startedAt: nil)
            else { throw AmbiguousMutation.outcome }
            return .comment(comment.readerComment(target: target))
        case .reply(let thread, let body):
            guard let comment = result.comment, comment.pullRequest?.id == target.pullRequestID,
                let parentID = before.thread?.root?.nodes.first?.id, comment.replyTo?.id == parentID,
                isSameComment(comment, body: body, target: target, startedAt: nil)
            else { throw AmbiguousMutation.outcome }
            return .reply(threadID: thread.id, comment: comment.readerComment(target: target))
        case .setThreadResolved(let thread, let resolved):
            guard let updated = result.thread, updated.id == thread.id,
                updated.pullRequest.id == target.pullRequestID, updated.isResolved == resolved
            else { throw AmbiguousMutation.outcome }
            return updated.update
        }
    }

    private func reconcile(
        _ prepared: PreparedPullRequestConversationWrite, before: Inspection, startedAt: Date
    ) async -> PullRequestConversationOutcome {
        let target = prepared.target
        guard !Task.isCancelled,
            let after = try? await inspect(target, action: prepared.action, reconcile: true)
        else { return .unconfirmed }

        switch prepared.action {
        case .editDescription(_, let replacement):
            if let body = after.pull.body, body.utf8.elementsEqual(replacement.utf8) {
                return .applied(.description(body))
            }
        case .comment(let body):
            return possibleMatch(
                after.pull.comments?.nodes ?? [], target: target, body: body, startedAt: startedAt, parentID: nil
            )
        case .reply(_, let body):
            guard let parentID = before.thread?.root?.nodes.first?.id,
                after.thread?.root?.nodes.first?.id == parentID
            else { return .unconfirmed }
            return possibleMatch(
                after.thread?.recent?.nodes ?? [], target: target, body: body, startedAt: startedAt, parentID: parentID
            )
        case .setThreadResolved(_, let resolved):
            if let updated = after.thread, updated.isResolved == resolved { return .applied(updated.update) }
        }
        return .unconfirmed
    }

    private func possibleMatch(
        _ comments: [CommentRecord], target: PullRequestWriteTarget, body: String,
        startedAt: Date, parentID: String?
    ) -> PullRequestConversationOutcome {
        let matches = comments.filter {
            $0.replyTo?.id == parentID && isSameComment($0, body: body, target: target, startedAt: startedAt)
        }
        guard matches.count == 1, let match = matches.first, let url = target.commentURL(match.url) else {
            return .unconfirmed
        }
        return .possibleMatch(url)
    }

    private func isSameComment(
        _ comment: CommentRecord, body: String, target: PullRequestWriteTarget, startedAt: Date?
    ) -> Bool {
        guard !comment.id.isEmpty, comment.author?.databaseId == target.identity.accountID,
            comment.author?.login.caseInsensitiveCompare(target.identity.accountLogin) == .orderedSame,
            comment.body.utf8.elementsEqual(body.utf8)
        else { return false }
        guard let startedAt else { return true }
        guard let timestamp = ISO8601DateFormatter().date(from: comment.createdAt) else { return false }
        // Provider timestamps have one-second precision and may differ from local time.
        let now = Date()
        let earliest = max(startedAt.addingTimeInterval(-5), now.addingTimeInterval(-120))
        return timestamp >= earliest && timestamp <= now.addingTimeInterval(5)
    }

    private func invalidateReader(_ target: PullRequestWriteTarget, action: PullRequestConversationAction) async {
        switch action {
        case .editDescription:
            await ForgeClient.shared.invalidate(target.profile.id, resource: target.resource + "/full")
        case .comment, .reply, .setThreadResolved:
            await ForgeClient.shared.invalidate(target.profile.id, resource: target.resource + "/discussion")
            if action.thread != nil {
                await ForgeClient.shared.invalidate(target.profile.id, resource: target.resource + "/thread")
            }
        }
    }

    private func decodeEnvelope<Value: Decodable>(_ data: Data) throws -> Value {
        let envelope = try JSONDecoder().decode(Envelope<Value>.self, from: data)
        if let errors = envelope.errors, !errors.isEmpty {
            if envelope.data == nil, errors.allSatisfy({ $0.type == "FORBIDDEN" || $0.type == "UNAUTHORIZED" }) {
                throw PullRequestWriteError.permission
            }
            if envelope.data == nil,
                errors.allSatisfy({ ["undefinedField", "variableRequiresValidType"].contains($0.extensions?.code ?? "") })
            {
                throw PullRequestWriteError.unsupported
            }
            throw AmbiguousMutation.outcome
        }
        guard let value = envelope.data else { throw AmbiguousMutation.outcome }
        return value
    }
}

extension PullRequestConversationWriter {
    private enum AmbiguousMutation: Error { case outcome }

    private struct Envelope<Value: Decodable>: Decodable {
        struct GraphError: Decodable {
            struct Extensions: Decodable { let code: String? }
            let type: String?
            let extensions: Extensions?
        }

        let data: Value?
        let errors: [GraphError]?
    }

    private struct Node: Decodable {
        let id: String
    }

    private struct CommentConnection: Decodable {
        private enum CodingKeys: String, CodingKey { case nodes }
        let nodes: [CommentRecord]

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            nodes = try values.decode([CommentRecord?].self, forKey: .nodes).compactMap { $0 }
        }
    }

    private struct CommentRecord: Decodable {
        struct Author: Decodable {
            let databaseId: Int?
            let login: String
        }

        let id: String
        let databaseId: Int?
        let author: Author?
        let body: String
        let url: String?
        let createdAt: String
        let viewerCanUpdate: Bool?
        let pullRequest: Node?
        let replyTo: Node?

        func readerComment(target: PullRequestWriteTarget) -> PullRequestComment {
            PullRequestComment(
                id: id, databaseID: databaseId, author: author?.login, body: body,
                url: target.commentURL(url), createdAt: createdAt,
                viewerCanUpdate: viewerCanUpdate, replyToID: replyTo?.id
            )
        }
    }

    private struct Inspection: Decodable {
        struct PullRequest: Decodable {
            private enum CodingKeys: String, CodingKey {
                case body, locked, viewerCanUpdate, comments
            }

            let target: ProviderPullRequestTarget
            let body: String?
            let locked: Bool
            let viewerCanUpdate: Bool
            let comments: CommentConnection?

            init(from decoder: Decoder) throws {
                target = try ProviderPullRequestTarget(from: decoder)
                let container = try decoder.container(keyedBy: CodingKeys.self)
                body = try container.decodeIfPresent(String.self, forKey: .body)
                locked = try container.decode(Bool.self, forKey: .locked)
                viewerCanUpdate = try container.decode(Bool.self, forKey: .viewerCanUpdate)
                comments = try container.decodeIfPresent(CommentConnection.self, forKey: .comments)
            }
        }

        let pull: PullRequest
        let thread: InspectedThread?
    }

    private struct InspectedThread: Decodable {
        let id: String
        let pullRequest: Node
        let isResolved: Bool
        let viewerCanReply: Bool?
        let viewerCanResolve: Bool
        let viewerCanUnresolve: Bool
        let root: CommentConnection?
        let recent: CommentConnection?

        var update: PullRequestConversationUpdate {
            .thread(
                threadID: id, resolved: isResolved,
                viewerCanResolve: viewerCanResolve, viewerCanUnresolve: viewerCanUnresolve
            )
        }
    }

    private struct MutationResult: Decodable {
        struct Payload: Decodable {
            struct UpdatedDescription: Decodable {
                let id: String
                let body: String
            }

            struct CommentEdge: Decodable {
                let node: CommentRecord?
            }

            let clientMutationId: String?
            let pullRequest: UpdatedDescription?
            let subject: Node?
            let commentEdge: CommentEdge?
            let comment: CommentRecord?
            let thread: InspectedThread?
        }

        let result: Payload?
    }

    private static let commentFields = """
        id databaseId body url createdAt viewerCanUpdate author { login ... on User { databaseId } }
        """
    private static let reviewCommentFields = "\(commentFields) pullRequest { id } replyTo { id }"

    private static let inspectionQuery = """
        query PullRequestActionState(
          $pullID: ID!, $threadID: ID!, $includeThread: Boolean!,
          $includeBody: Boolean!, $includeRoot: Boolean!, $generalComments: Boolean!, $threadReplies: Boolean!
        ) {
          pull: node(id: $pullID) {
            ... on PullRequest {
              id number url headRefOid baseRefOid state
              repository { id nameWithOwner }
              locked viewerCanUpdate
              body @include(if: $includeBody)
              comments(last: 15) @include(if: $generalComments) { nodes { \(commentFields) } }
            }
          }
          thread: node(id: $threadID) @include(if: $includeThread) {
            ... on PullRequestReviewThread {
              id pullRequest { id } isResolved viewerCanReply viewerCanResolve viewerCanUnresolve
              root: comments(first: 1) @include(if: $includeRoot) { nodes { \(reviewCommentFields) } }
              recent: comments(last: 15) @include(if: $threadReplies) { nodes { \(reviewCommentFields) } }
            }
          }
        }
        """
}
