import Foundation

enum PullRequestMergeProvider {
    struct Envelope<Value: Decodable>: Decodable {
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
        let viewer: Viewer
        let node: Snapshot?
    }

    struct Snapshot: Decodable {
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
            let container = try decoder.container(keyedBy: SnapshotKeys.self)
            title = try container.decode(String.self, forKey: .title)
            body = try container.decode(String.self, forKey: .body)
            headRefName = try container.decode(String.self, forKey: .headRefName)
            baseRefName = try container.decode(String.self, forKey: .baseRefName)
            headRepositoryOwner = try container.decodeIfPresent(HeadOwner.self, forKey: .headRepositoryOwner)
            isDraft = try container.decode(Bool.self, forKey: .isDraft)
            merged = try container.decode(Bool.self, forKey: .merged)
            mergeCommit = try container.decodeIfPresent(CommitID.self, forKey: .mergeCommit)
            mergeable = try container.decode(String.self, forKey: .mergeable)
            mergeStateStatus = try container.decode(String.self, forKey: .mergeStateStatus)
            reviewDecision = try container.decodeIfPresent(String.self, forKey: .reviewDecision)
            canBeRebased = try container.decode(Bool.self, forKey: .canBeRebased)
            isMergeQueueEnabled = try container.decode(Bool.self, forKey: .isMergeQueueEnabled)
            isInMergeQueue = try container.decode(Bool.self, forKey: .isInMergeQueue)
            mergeQueue = try container.decodeIfPresent(Queue.self, forKey: .mergeQueue)
            mergeQueueEntry = try container.decodeIfPresent(QueueEntry.self, forKey: .mergeQueueEntry)
            repository = try container.decode(Repository.self, forKey: .repository)
            baseRef = try container.decodeIfPresent(Ref.self, forKey: .baseRef)
            commits = try container.decode(Commits.self, forKey: .commits)
            latestOpinionatedReviews = try container.decodeIfPresent(Reviews.self, forKey: .latestOpinionatedReviews)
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

        var completeReviewDecisions: [ReviewDecision]? {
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
        let mergePullRequest: Mutation?
        let enqueuePullRequest: Mutation?
    }

    struct Pull: Decodable {
        let target: ProviderPullRequestTarget
        let merged: Bool
        let mergeCommit: CommitID?
        let baseRefName: String

        init(from decoder: Decoder) throws {
            target = try ProviderPullRequestTarget(from: decoder)
            let container = try decoder.container(keyedBy: PullKeys.self)
            baseRefName = try container.decode(String.self, forKey: .baseRefName)
            merged = try container.decode(Bool.self, forKey: .merged)
            mergeCommit = try container.decodeIfPresent(CommitID.self, forKey: .mergeCommit)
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
}

extension PullRequestMergeProvider {
    struct Extensions: Decodable { let code: String? }

    struct Failure: Decodable {
        let type: String?
        let extensions: Extensions?

        var unsupportedField: Bool {
            ["undefinedField", "undefinedType", "argumentNotAccepted"].contains(extensions?.code ?? "")
        }
    }

    struct Viewer: Decodable { let login: String }

    struct HeadOwner: Decodable { let login: String }

    struct Rule: Decodable { let requiresLinearHistory: Bool }

    struct RuleNode: Decodable { let type: String }

    struct PageInfo: Decodable { let hasNextPage: Bool }

    struct Rules: Decodable {
        let nodes: [RuleNode?]?
        let pageInfo: PageInfo

        var blocksMergeCommit: Bool {
            pageInfo.hasNextPage || nodes?.contains { $0?.type == "REQUIRED_LINEAR_HISTORY" } == true
        }
    }

    struct Ref: Decodable {
        let branchProtectionRule: Rule?
        let rules: Rules?
    }

    struct Checks: Decodable { let state: String }

    struct Commit: Decodable {
        let oid: String
        let messageHeadline: String?
        let messageBody: String?
        let statusCheckRollup: Checks?
    }

    struct CommitNode: Decodable { let commit: Commit }

    struct Commits: Decodable {
        let totalCount: Int
        let nodes: [CommitNode?]?
    }

    struct ReviewDecision: Decodable, Equatable {
        let id: String
        let state: String
        let submittedAt: String?
        let commit: CommitID?
    }

    struct Reviews: Decodable {
        let nodes: [ReviewDecision?]?
        let pageInfo: PageInfo
    }

    struct Configuration: Decodable, Equatable { let mergeMethod: String? }

    struct Queue: Decodable, Equatable {
        let id: String
        let configuration: Configuration?
    }

    struct Mutation: Decodable {
        let clientMutationId: String?
        let pullRequest: Pull?
        let mergeQueueEntry: QueueEntry?
    }

    private enum SnapshotKeys: String, CodingKey {
        case title, body, headRefName, baseRefName, headRepositoryOwner, isDraft, merged, mergeCommit
        case mergeable, mergeStateStatus, reviewDecision, canBeRebased, isMergeQueueEnabled, isInMergeQueue
        case mergeQueue, mergeQueueEntry, repository, baseRef, commits, latestOpinionatedReviews
    }

    private enum PullKeys: String, CodingKey { case merged, mergeCommit, baseRefName }
}

extension PullRequestMergeProvider {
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
