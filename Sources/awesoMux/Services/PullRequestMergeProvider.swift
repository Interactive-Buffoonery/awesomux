import Foundation

enum PullRequestMergeProvider {
    struct Envelope<Value: Decodable>: Decodable {
        struct Failure: Decodable {
            struct Extensions: Decodable { let code: String? }

            let type: String?
            let extensions: Extensions?

            var unsupportedField: Bool {
                ["undefinedField", "undefinedType", "argumentNotAccepted"].contains(extensions?.code ?? "")
            }
        }

        let data: Value?
        let errors: [Failure]?

        var refused: Bool {
            guard let errors, !errors.isEmpty else { return false }
            return errors.allSatisfy { error in
                ["FORBIDDEN", "NOT_FOUND", "UNPROCESSABLE", "VALIDATION_FAILED"].contains(error.type ?? "")
            }
        }
    }

    struct Query: Decodable {
        struct Viewer: Decodable { let login: String }
        let viewer: Viewer
        let node: Snapshot?
    }

    struct Snapshot: Decodable {
        enum CodingKeys: String, CodingKey {
            case title, body, headRefName, baseRefName, headRepositoryOwner, isDraft, merged, mergeCommit
            case mergeable, mergeStateStatus, reviewDecision, canBeRebased, isMergeQueueEnabled, isInMergeQueue
            case mergeQueue, mergeQueueEntry, repository, baseRef, commits, latestOpinionatedReviews
        }

        struct HeadOwner: Decodable { let login: String }
        struct Ref: Decodable {
            struct Rule: Decodable { let requiresLinearHistory: Bool }
            struct Rules: Decodable {
                struct Node: Decodable { let type: String }
                struct PageInfo: Decodable { let hasNextPage: Bool }

                let nodes: [Node?]?
                let pageInfo: PageInfo

                var blocksMergeCommit: Bool {
                    pageInfo.hasNextPage || nodes?.contains { $0?.type == "REQUIRED_LINEAR_HISTORY" } == true
                }
            }

            let branchProtectionRule: Rule?
            let rules: Rules?
        }
        struct Commit: Decodable {
            struct Checks: Decodable { let state: String }
            let oid: String
            let messageHeadline: String?
            let messageBody: String?
            let statusCheckRollup: Checks?
        }
        struct Commits: Decodable {
            struct Node: Decodable { let commit: Commit }
            let totalCount: Int
            let nodes: [Node?]?
        }
        struct Reviews: Decodable {
            struct Node: Decodable, Equatable {
                let id: String
                let state: String
                let submittedAt: String?
                let commit: CommitID?
            }
            struct PageInfo: Decodable { let hasNextPage: Bool }
            let nodes: [Node?]?
            let pageInfo: PageInfo
        }
        struct Queue: Decodable, Equatable {
            struct Configuration: Decodable, Equatable { let mergeMethod: String? }
            let id: String
            let configuration: Configuration?
        }

        let target: ProviderPullRequestTarget
        let title: String
        let body: String
        let headRefName: String
        let baseRefName: String
        let headRepositoryOwner: HeadOwner?
        let isDraft: Bool
        let merged: Bool
        let mergeCommit: CommitID?
        let mergeable: String
        let mergeStateStatus: String
        let reviewDecision: String?
        let canBeRebased: Bool
        let isMergeQueueEnabled: Bool
        let isInMergeQueue: Bool
        let mergeQueue: Queue?
        let mergeQueueEntry: QueueEntry?
        let repository: Repository
        let baseRef: Ref?
        let commits: Commits
        let latestOpinionatedReviews: Reviews?

        init(from decoder: Decoder) throws {
            target = try ProviderPullRequestTarget(from: decoder)
            let c = try decoder.container(keyedBy: CodingKeys.self)
            title = try c.decode(String.self, forKey: .title)
            body = try c.decode(String.self, forKey: .body)
            headRefName = try c.decode(String.self, forKey: .headRefName)
            baseRefName = try c.decode(String.self, forKey: .baseRefName)
            headRepositoryOwner = try c.decodeIfPresent(HeadOwner.self, forKey: .headRepositoryOwner)
            isDraft = try c.decode(Bool.self, forKey: .isDraft)
            merged = try c.decode(Bool.self, forKey: .merged)
            mergeCommit = try c.decodeIfPresent(CommitID.self, forKey: .mergeCommit)
            mergeable = try c.decode(String.self, forKey: .mergeable)
            mergeStateStatus = try c.decode(String.self, forKey: .mergeStateStatus)
            reviewDecision = try c.decodeIfPresent(String.self, forKey: .reviewDecision)
            canBeRebased = try c.decode(Bool.self, forKey: .canBeRebased)
            isMergeQueueEnabled = try c.decode(Bool.self, forKey: .isMergeQueueEnabled)
            isInMergeQueue = try c.decode(Bool.self, forKey: .isInMergeQueue)
            mergeQueue = try c.decodeIfPresent(Queue.self, forKey: .mergeQueue)
            mergeQueueEntry = try c.decodeIfPresent(QueueEntry.self, forKey: .mergeQueueEntry)
            repository = try c.decode(Repository.self, forKey: .repository)
            baseRef = try c.decodeIfPresent(Ref.self, forKey: .baseRef)
            commits = try c.decode(Commits.self, forKey: .commits)
            latestOpinionatedReviews = try c.decodeIfPresent(Reviews.self, forKey: .latestOpinionatedReviews)
        }

        var headCommit: Commit? {
            guard let commit = commits.nodes?.compactMap({ $0 }).last?.commit, commit.oid == target.headRefOid else { return nil }
            return commit
        }

        var observations: PullRequestMergeObservations {
            PullRequestMergeObservations(
                mergeState: mergeStateStatus, reviewDecision: reviewDecision,
                checks: headCommit?.statusCheckRollup?.state)
        }

        var completeReviewDecisions: [Reviews.Node]? {
            guard let reviews = latestOpinionatedReviews, !reviews.pageInfo.hasNextPage,
                let nodes = reviews.nodes
            else { return nil }
            let decisions = nodes.compactMap { $0 }
            return decisions.count == nodes.count ? decisions.sorted { $0.id < $1.id } : nil
        }

        var allowedOptions: [PullRequestMergeOption] {
            var options: [PullRequestMergeOption] = []
            if repository.mergeCommitAllowed, baseRef?.branchProtectionRule?.requiresLinearHistory != true,
                baseRef?.rules?.blocksMergeCommit != true
            {
                let commitTitle: String? =
                    switch repository.mergeCommitTitle {
                    case "PR_TITLE": title
                    case "MERGE_MESSAGE": headRepositoryOwner.map { "Merge pull request #\(target.number) from \($0.login)/\(headRefName)" }
                    default: nil
                    }
                let message: String? =
                    switch repository.mergeCommitMessage {
                    case "BLANK": ""
                    case "PR_TITLE": title
                    case "PR_BODY": body
                    default: nil
                    }
                options.append(
                    PullRequestMergeOption(
                        method: .merge, commitTitle: commitTitle, commitMessage: message))
            }
            if repository.squashMergeAllowed {
                let commitTitle: String? =
                    switch repository.squashMergeCommitTitle {
                    case "PR_TITLE": title
                    case "COMMIT_OR_PR_TITLE":
                        commits.totalCount == 1 ? headCommit?.messageHeadline : title
                    default: nil
                    }
                let message: String? =
                    switch repository.squashMergeCommitMessage {
                    case "BLANK": ""
                    case "PR_BODY": body
                    case "COMMIT_MESSAGES":
                        commits.totalCount == 1 ? headCommit?.messageBody : nil
                    default: nil
                    }
                options.append(
                    PullRequestMergeOption(
                        method: .squash, commitTitle: commitTitle, commitMessage: message))
            }
            if repository.rebaseMergeAllowed, canBeRebased {
                options.append(
                    PullRequestMergeOption(
                        method: .rebase, commitTitle: nil, commitMessage: nil))
            }
            return options
        }
    }

    struct CommitID: Decodable, Equatable { let oid: String }

    struct Repository: Decodable, Equatable {
        let viewerPermission: String?
        let viewerDefaultMergeMethod: String
        let mergeCommitAllowed: Bool
        let squashMergeAllowed: Bool
        let rebaseMergeAllowed: Bool
        let mergeCommitTitle: String
        let mergeCommitMessage: String
        let squashMergeCommitTitle: String
        let squashMergeCommitMessage: String
    }

    struct Receipt: Decodable {
        struct Mutation: Decodable {
            let clientMutationId: String?
            let pullRequest: Pull?
            let mergeQueueEntry: QueueEntry?
        }

        let mergePullRequest: Mutation?
        let enqueuePullRequest: Mutation?
    }

    struct Pull: Decodable {
        let target: ProviderPullRequestTarget
        let merged: Bool
        let mergeCommit: CommitID?
        let baseRefName: String

        private enum CodingKeys: String, CodingKey { case merged, mergeCommit, baseRefName }

        init(from decoder: Decoder) throws {
            target = try ProviderPullRequestTarget(from: decoder)
            let c = try decoder.container(keyedBy: CodingKeys.self)
            baseRefName = try c.decode(String.self, forKey: .baseRefName)
            merged = try c.decode(Bool.self, forKey: .merged)
            mergeCommit = try c.decodeIfPresent(CommitID.self, forKey: .mergeCommit)
        }
    }

    struct QueueEntry: Decodable {
        let id: String
        let state: String
        let position: Int
        let headCommit: CommitID?
        let pullRequest: Pull?

        var knownPosition: PullRequestQueuePosition {
            PullRequestQueuePosition(entryID: id, state: state, position: position > 0 ? position : nil)
        }
    }

    static let targetFields = """
        id number url state headRefOid baseRefOid
        """

    static let snapshotDocument = snapshotQuery(ruleFields: "")
    static let githubSnapshotDocument = snapshotQuery(ruleFields: githubRuleFields)

    private static let githubRuleFields = """
        rules(first: 30) { nodes { type } pageInfo { hasNextPage } }
        """

    private static func snapshotQuery(ruleFields: String) -> String {
        """
        query PullRequestMergeSnapshot($id: ID!) {
          viewer { login }
          node(id: $id) {
            ... on PullRequest {
              \(targetFields)
              title body headRefName baseRefName headRepositoryOwner { login }
              isDraft merged mergeCommit { oid } mergeable mergeStateStatus reviewDecision canBeRebased
              isMergeQueueEnabled isInMergeQueue mergeQueue { id configuration { mergeMethod } }
              mergeQueueEntry { id state position headCommit { oid } }
              baseRef {
                branchProtectionRule { requiresLinearHistory }
                \(ruleFields)
              }
              repository {
                id nameWithOwner viewerPermission viewerDefaultMergeMethod
                mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed
                mergeCommitTitle mergeCommitMessage squashMergeCommitTitle squashMergeCommitMessage
              }
              commits(last: 1) {
                totalCount
                nodes { commit { oid messageHeadline messageBody statusCheckRollup { state } } }
              }
              latestOpinionatedReviews(first: 50) {
                nodes { id state submittedAt commit { oid } }
                pageInfo { hasNextPage }
              }
            }
          }
        }
        """
    }

    static let pullFields = """
        \(targetFields)
        repository { id nameWithOwner }
        baseRefName merged mergeCommit { oid }
        """

    static let mergeDocument = """
        mutation AwesoMuxMerge($input: MergePullRequestInput!) {
          mergePullRequest(input: $input) { clientMutationId pullRequest { \(pullFields) } }
        }
        """

    static let queueDocument = """
        mutation AwesoMuxEnqueue($input: EnqueuePullRequestInput!) {
          enqueuePullRequest(input: $input) {
            clientMutationId
            mergeQueueEntry { id state position headCommit { oid } pullRequest { \(pullFields) } }
          }
        }
        """
}
