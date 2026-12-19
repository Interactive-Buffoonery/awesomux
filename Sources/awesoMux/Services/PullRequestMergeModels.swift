import AwesoMuxCore
import Foundation

enum PullRequestMergeMethod: String, CaseIterable, Identifiable, Sendable {
    case merge = "MERGE"
    case squash = "SQUASH"
    case rebase = "REBASE"

    var id: Self { self }

    var title: String {
        switch self {
        case .merge: String(localized: "Create a merge commit")
        case .squash: String(localized: "Squash and merge")
        case .rebase: String(localized: "Rebase and merge")
        }
    }
}

struct PullRequestMergeOption: Equatable, Identifiable, Sendable {
    let method: PullRequestMergeMethod
    let commitTitle: String?
    let commitMessage: String?

    var id: PullRequestMergeMethod { method }
    var acceptsCommitMessage: Bool { method != .rebase }
}

struct PullRequestMergeObservations: Equatable, Sendable {
    let mergeState: String
    let reviewDecision: String?
    let checks: String?
}

struct PullRequestMergeConfirmation: Identifiable, Sendable {
    enum Kind: Sendable {
        case merge
        case queue
    }

    let id: UUID
    let target: PullRequestWriteTarget
    let kind: Kind
    let title: String
    let headRef: String
    let baseRef: String
    let observations: PullRequestMergeObservations
    let options: [PullRequestMergeOption]
    let preferredMethod: PullRequestMergeMethod?
    let queueMethod: PullRequestMergeMethod?
}

enum PullRequestMergePreparation: Sendable {
    case confirm(PullRequestMergeConfirmation)
    case unavailable(PullRequestMergeUnavailable)
    case existing(PullRequestMergeOutcome)
}

struct PullRequestMergeUnavailable: Sendable {
    enum Reason: Sendable {
        case draft, closed, providerBlocked, providerUndetermined, permission, unsupported
    }

    let reason: Reason
    let observations: PullRequestMergeObservations?
}

enum PullRequestMergeAction: Sendable {
    case merge(method: PullRequestMergeMethod, commitTitle: String?, commitMessage: String?)
    case joinQueue
}

struct PullRequestQueuePosition: Equatable, Sendable {
    let entryID: String
    let state: String
    let position: Int?
}

enum PullRequestMergeOutcome: Sendable {
    case merged(commitOID: String?)
    case queued(PullRequestQueuePosition)
    case pending
    case refused
    case uncertain
    case leftQueue
}
