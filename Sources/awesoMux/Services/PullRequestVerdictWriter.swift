import Foundation

actor PullRequestVerdictWriter {
    static let shared = PullRequestVerdictWriter()

    private struct Attempt: Sendable {
        let confirmation: PullRequestReviewConfirmation
        let priorReviewIDs: Set<String>
    }

    private var active: Set<PullRequestWriteCollisionKey> = []
    private var uncertain: [PullRequestWriteCollisionKey: Attempt] = [:]
    private var usedConfirmations: [UUID: ContinuousClock.Instant] = [:]

    func submit(_ confirmation: PullRequestReviewConfirmation) async throws -> PullRequestReviewReceipt {
        let target = confirmation.target
        let key = target.collisionKey
        let now = ContinuousClock.now
        usedConfirmations = usedConfirmations.filter { $0.value > now }
        guard confirmation.expiresAt > now else { throw PullRequestWriteError.expiredConfirmation }
        guard usedConfirmations[confirmation.id] == nil else {
            throw PullRequestReviewSubmissionError.confirmationAlreadyUsed
        }
        guard uncertain[key] == nil else { throw PullRequestWriteError.unresolvedPreviousWrite }
        guard active.insert(key).inserted else { throw PullRequestWriteError.alreadySubmitting }
        defer { active.remove(key) }

        let preflight = try await read(target, forReconciliation: false)
        guard preflight.record.state == "OPEN" && target.state == .open else {
            throw PullRequestWriteError.revisionChanged
        }
        let selfReview =
            preflight.viewerDidAuthor
            || preflight.author?.login.caseInsensitiveCompare(target.identity.accountLogin) == .orderedSame
        guard !selfReview || confirmation.verdict == .comment else {
            throw PullRequestWriteError.permission
        }
        guard let pendingCount = preflight.pending?.totalCount else { throw PullRequestWriteError.unsupported }
        guard pendingCount == 0 else { throw PullRequestReviewSubmissionError.providerReviewPending }
        guard let previous = preflight.recent else { throw PullRequestWriteError.unsupported }
        guard confirmation.expiresAt > .now else { throw PullRequestWriteError.expiredConfirmation }
        try Task.checkCancellation()

        let attempt = Attempt(confirmation: confirmation, priorReviewIDs: Set(previous.reviews.map(\.id)))
        let input = MutationInput(
            clientMutationId: confirmation.id.uuidString, pullRequestId: target.pullRequestID,
            commitOID: confirmation.revision.head, event: confirmation.verdict.rawValue,
            body: confirmation.body.isEmpty ? nil : confirmation.body,
            threads: confirmation.threads.isEmpty ? nil : confirmation.threads
        )
        let variables = try JSONEncoder().encode(MutationVariables(input: input))
        usedConfirmations[confirmation.id] = confirmation.expiresAt

        do {
            let data = try await request(target, document: Self.mutation, variables: variables, phase: "submit")
            let envelope = try JSONDecoder().decode(Envelope<MutationResult>.self, from: data)
            try envelope.checkErrors(mutation: true)
            guard let result = envelope.data?.addPullRequestReview,
                result.clientMutationId == input.clientMutationId,
                let review = result.pullRequestReview,
                matches(review, attempt: attempt, directResponse: true)
            else { throw PullRequestReviewSubmissionError.outcomeUnknown }
            return await receipt(review, confirmation: confirmation, recovered: false)
        } catch ForgeMutationDispatchError.verificationFailed {
            throw PullRequestWriteError.verificationFailed
        } catch {
            if Self.definitivelyRejected(error) { throw error }
            uncertain[key] = attempt
            if !Task.isCancelled, let recovered = try? await recover(attempt, using: target) {
                uncertain.removeValue(forKey: key)
                return recovered
            }
            throw PullRequestReviewSubmissionError.outcomeUnknown
        }
    }

    func reconcile(target: PullRequestWriteTarget) async throws -> PullRequestReviewReceipt? {
        let key = target.collisionKey
        guard let attempt = uncertain[key] else { return nil }
        guard active.insert(key).inserted else { throw PullRequestWriteError.alreadySubmitting }
        defer { active.remove(key) }
        let original = attempt.confirmation.target
        guard target.identity == original.identity else {
            throw PullRequestWriteError.connectionChanged
        }
        guard target.repositoryID == original.repositoryID, target.pullRequestID == original.pullRequestID else {
            throw PullRequestWriteError.targetChanged
        }
        let result = try await recover(attempt, using: target)
        uncertain.removeValue(forKey: key)
        return result
    }

    private func recover(_ attempt: Attempt, using target: PullRequestWriteTarget) async throws -> PullRequestReviewReceipt {
        let document = try await read(target, forReconciliation: true)
        let expectedThreads = attempt.confirmation.threads
        let candidates =
            document.recent?.reviews.filter { review in
                guard matches(review, attempt: attempt) else { return false }
                let threads = document.reviewThreads?.threads.filter { $0.root?.pullRequestReview?.id == review.id } ?? []
                if expectedThreads.isEmpty { return threads.isEmpty }
                guard threads.count == expectedThreads.count else { return false }
                return expectedThreads.allSatisfy { expected in
                    threads.filter { $0.matches(expected) }.count == 1
                }
            } ?? []
        guard candidates.count == 1, let review = candidates.first else {
            throw PullRequestReviewSubmissionError.outcomeUnknown
        }
        return await receipt(review, confirmation: attempt.confirmation, recovered: true)
    }

    private func matches(_ review: Review, attempt: Attempt, directResponse: Bool = false) -> Bool {
        let confirmation = attempt.confirmation
        guard !review.id.isEmpty, !attempt.priorReviewIDs.contains(review.id),
            let reviewer = review.author?.login,
            reviewer.caseInsensitiveCompare(confirmation.target.identity.accountLogin) == .orderedSame
        else { return false }
        return review.state == confirmation.verdict.providerState
            && review.pullRequest.id == confirmation.target.pullRequestID
            && review.commit?.oid.lowercased() == confirmation.revision.head
            && (directResponse || Self.normalized(review.body) == Self.normalized(confirmation.body))
            && review.comments.totalCount == confirmation.threads.count
    }

    private func receipt(
        _ review: Review, confirmation: PullRequestReviewConfirmation, recovered: Bool
    ) async -> PullRequestReviewReceipt {
        let target = confirmation.target
        await ForgeClient.shared.invalidate(
            target.profile.id,
            resources: [
                target.resource + "/full", target.resource + "/probe", target.resource + "/discussion", target.resource + "/thread",
            ]
        )
        return PullRequestReviewReceipt(
            id: review.id, commitOID: confirmation.revision.head, verdict: confirmation.verdict, recovered: recovered
        )
    }

    private func read(_ target: PullRequestWriteTarget, forReconciliation: Bool) async throws -> Preflight {
        let variables = try JSONEncoder().encode(
            ReadVariables(
                id: target.pullRequestID, login: target.identity.accountLogin,
                reconcile: forReconciliation
            ))
        let data = try await request(
            target, document: Self.preflight, variables: variables,
            phase: forReconciliation ? "reconcile" : "preflight"
        )
        let envelope = try JSONDecoder().decode(Envelope<PreflightResult>.self, from: data)
        try envelope.checkErrors(mutation: false)
        guard let payload = envelope.data, let record = payload.node else { throw PullRequestWriteError.targetChanged }
        guard payload.viewer.databaseId == target.identity.accountID,
            payload.viewer.login.caseInsensitiveCompare(target.identity.accountLogin) == .orderedSame
        else { throw PullRequestWriteError.connectionChanged }
        try target.verifyPullRequest(record.record, requireRevision: !forReconciliation)
        if !forReconciliation {
            guard let permission = record.repository.viewerPermission,
                ["ADMIN", "MAINTAIN", "WRITE", "TRIAGE", "READ"].contains(permission)
            else { throw PullRequestWriteError.permission }
        }
        return record
    }

    private func request(
        _ target: PullRequestWriteTarget, document: String, variables: Data, phase: String
    ) async throws -> Data {
        let response = try await ForgeClient.shared.requestWithIdentity(
            target.profile,
            request: .graphQL(
                document: document, variables: variables, mutation: phase == "submit",
                resourceKey: "review:\(target.resource):\(phase)"
            ),
            intent: .explicit, requiredCredentialGeneration: target.credentialGeneration, fresh: true
        )
        guard response.credentialGeneration == target.credentialGeneration else {
            throw PullRequestWriteError.connectionChanged
        }
        return response.data
    }

    private static func definitivelyRejected(_ error: Error) -> Bool {
        switch error {
        case PullRequestWriteError.unsupported, PullRequestWriteError.refused,
            ForgeError.invalidRequest, ForgeError.unsupported, ForgeError.authenticationRequired,
            ForgeError.accountMismatch, ForgeError.forbidden, ForgeError.notFound, ForgeError.profileChanged,
            ForgeError.paused, ForgeError.providerStatus(422):
            true
        default:
            false
        }
    }

    private static func normalized(_ text: String) -> String {
        let value = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard let end = value.lastIndex(where: { !$0.isWhitespace }) else { return "" }
        return String(value[...end])
    }

    private static let reviewFields = """
        id body state author { login } commit { oid }
        pullRequest { id }
        comments(first: 1) { totalCount }
        """

    private static let preflight = """
        query ReviewPreflight($id: ID!, $login: String!, $reconcile: Boolean!) {
            rateLimit { cost }
            viewer { databaseId login }
            node(id: $id) {
                ... on PullRequest {
                    id number url state baseRefOid headRefOid viewerDidAuthor author { login }
                    repository { id nameWithOwner viewerPermission }
                    pending: reviews(first: 1, author: $login, states: [PENDING]) { totalCount }
                    recent: reviews(last: 10, author: $login) { nodes { \(reviewFields) } }
                    reviewThreads(last: 40) @include(if: $reconcile) {
                        nodes {
                            path diffSide startDiffSide line originalLine startLine originalStartLine
                            comments(first: 1) { nodes { body pullRequestReview { id } } }
                        }
                    }
                }
            }
        }
        """

    private static let mutation = """
        mutation SubmitReview($input: AddPullRequestReviewInput!) {
            addPullRequestReview(input: $input) {
                clientMutationId
                pullRequestReview { \(reviewFields) }
            }
        }
        """
}

private extension PullRequestVerdictWriter {
    struct ReadVariables: Encodable {
        let id: String
        let login: String
        let reconcile: Bool
    }

    struct MutationVariables: Encodable {
        let input: MutationInput
    }

    struct MutationInput: Encodable {
        let clientMutationId: String
        let pullRequestId: String
        let commitOID: String
        let event: String
        let body: String?
        let threads: [PullRequestReviewConfirmation.Thread]?
    }

    struct Review: Decodable {
        struct Commit: Decodable { let oid: String }
        struct Author: Decodable { let login: String }
        struct Target: Decodable { let id: String }
        let id: String
        let body: String
        let state: String
        let author: Author?
        let commit: Commit?
        let pullRequest: Target
        let comments: Count
    }

    struct ReviewConnection: Decodable {
        let nodes: [Review?]?
        var reviews: [Review] { nodes?.compactMap { $0 } ?? [] }
    }

    struct Thread: Decodable {
        struct Root: Decodable {
            struct ReviewID: Decodable { let id: String }
            let body: String
            let pullRequestReview: ReviewID?
        }

        struct Comments: Decodable {
            let nodes: [Root?]?
        }

        let path: String
        let diffSide: String
        let startDiffSide: String?
        let line: Int?
        let originalLine: Int?
        let startLine: Int?
        let originalStartLine: Int?
        let comments: Comments
        var root: Root? { comments.nodes?.compactMap { $0 }.first }

        func matches(_ draft: PullRequestReviewConfirmation.Thread) -> Bool {
            path.utf8.elementsEqual(draft.path.utf8)
                && diffSide == draft.side
                && (originalLine ?? line) == draft.line
                && (originalStartLine ?? startLine) == draft.startLine
                && (draft.startSide == nil || startDiffSide == draft.startSide)
                && root.map { PullRequestVerdictWriter.normalized($0.body) == PullRequestVerdictWriter.normalized(draft.body) } == true
        }
    }

    struct ThreadConnection: Decodable {
        let nodes: [Thread?]?
        var threads: [Thread] { nodes?.compactMap { $0 } ?? [] }
    }

    struct Count: Decodable { let totalCount: Int }

    struct Preflight: Decodable {
        struct Repository: Decodable {
            let id: String
            let nameWithOwner: String
            let viewerPermission: String?
        }

        let id: String
        let number: Int
        let url: String
        let repository: Repository
        let headRefOid: String
        let baseRefOid: String
        let state: String
        let viewerDidAuthor: Bool
        let author: Review.Author?
        let pending: Count?
        let recent: ReviewConnection?
        let reviewThreads: ThreadConnection?

        var record: ProviderPullRequestTarget {
            ProviderPullRequestTarget(
                id: id, number: number, url: url,
                repository: .init(id: repository.id, nameWithOwner: repository.nameWithOwner),
                headRefOid: headRefOid, baseRefOid: baseRefOid, state: state
            )
        }
    }

    struct PreflightResult: Decodable {
        struct Viewer: Decodable {
            let databaseId: Int?
            let login: String
        }
        let viewer: Viewer
        let node: Preflight?
    }

    struct MutationResult: Decodable {
        struct Payload: Decodable {
            let clientMutationId: String?
            let pullRequestReview: Review?
        }
        let addPullRequestReview: Payload?
    }

    struct Envelope<Value: Decodable>: Decodable {
        struct Failure: Decodable {
            struct Extensions: Decodable { let code: String? }
            let type: String?
            let path: [PathComponent]?
            let extensions: Extensions?
        }

        enum PathComponent: Decodable, Equatable {
            case field(String)
            case index(Int)

            init(from decoder: any Decoder) throws {
                let single = try decoder.singleValueContainer()
                if let field = try? single.decode(String.self) {
                    self = .field(field)
                } else {
                    self = .index(try single.decode(Int.self))
                }
            }
        }

        let data: Value?
        let errors: [Failure]?

        func checkErrors(mutation: Bool) throws {
            guard let errors, !errors.isEmpty else { return }
            if errors.allSatisfy({
                guard let code = $0.extensions?.code else { return false }
                return ["undefinedField", "undefinedType", "argumentNotAccepted"].contains(code)
            }) {
                throw PullRequestWriteError.unsupported
            }
            if !mutation || errors.allSatisfy({ $0.path == [.field("addPullRequestReview")] }) {
                if errors.allSatisfy({ $0.type == "FORBIDDEN" }) { throw ForgeError.forbidden }
                if errors.allSatisfy({ $0.type == "NOT_FOUND" }) { throw ForgeError.notFound }
                if errors.allSatisfy({ $0.type == "UNPROCESSABLE" || $0.type == "VALIDATION" }) {
                    throw PullRequestWriteError.refused
                }
            }
            if mutation { throw PullRequestReviewSubmissionError.outcomeUnknown }
            throw PullRequestWriteError.verificationFailed
        }
    }
}
