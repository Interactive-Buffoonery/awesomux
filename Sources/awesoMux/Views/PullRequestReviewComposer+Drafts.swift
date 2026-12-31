import AwesoMuxCore
import DesignSystem
import Observation
import SwiftUI

@MainActor
@Observable
final class PullRequestReviewDraftStore {
    static let shared = PullRequestReviewDraftStore()

    struct Key: Hashable {
        let identity: PullRequestIdentity
        let providerID: String
        let repositoryID: String
        let generation: UUID
        let base: String
        let head: String

        init(_ target: PullRequestWriteTarget) {
            identity = target.identity
            providerID = target.pullRequestID
            repositoryID = target.repositoryID
            generation = target.credentialGeneration
            base = target.baseOID.lowercased()
            head = target.headOID.lowercased()
        }

        func matchesVerifiedIdentity(_ other: Self) -> Bool {
            identity == other.identity && providerID == other.providerID && repositoryID == other.repositoryID
        }

        func conflictsWithSubmission(_ other: Self) -> Bool {
            PullRequestWriteCollisionKey(identity, pullRequestID: providerID)
                == PullRequestWriteCollisionKey(other.identity, pullRequestID: other.providerID)
        }
    }

    struct Line: Identifiable {
        let id = UUID()
        let location: UnifiedPatch.Location
        var body = ""
    }

    struct Draft {
        var verdict: PullRequestReviewVerdict = .comment
        var body = ""
        var lines: [Line] = []
        var confirmation: PullRequestReviewConfirmation?
        var message: String?
        var isUncertain = false
        var isSubmitting = false

        var hasContent: Bool {
            !body.isEmpty || !lines.isEmpty || confirmation != nil || (verdict != .comment && !isUncertain)
        }
    }

    private var drafts: [Key: Draft] = [:]
    private var targets: [Key: PullRequestWriteTarget] = [:]

    func register(_ target: PullRequestWriteTarget) {
        targets[Key(target)] = target
    }

    func earlierDrafts(than target: PullRequestWriteTarget) -> [PullRequestWriteTarget] {
        let current = Key(target)
        return targets.filter { key, _ in
            key != current && key.matchesVerifiedIdentity(current)
                && drafts[key].map { $0.hasContent || $0.isUncertain || $0.isSubmitting } == true
        }
        .sorted { left, right in
            let leftUncertain = drafts[left.key]?.isUncertain == true
            let rightUncertain = drafts[right.key]?.isUncertain == true
            if leftUncertain != rightUncertain { return leftUncertain }
            if left.key.head != right.key.head { return left.key.head < right.key.head }
            if left.key.base != right.key.base { return left.key.base < right.key.base }
            return left.key.generation.uuidString < right.key.generation.uuidString
        }
        .map(\.value)
    }

    func hasBlockedReviewOnAnotherProfile(for key: Key) -> Bool {
        drafts.contains { other, draft in
            other.identity.profileID != key.identity.profileID
                && other.conflictsWithSubmission(key) && (draft.isSubmitting || draft.isUncertain)
        }
    }

    subscript(key: Key) -> Draft {
        get { drafts[key] ?? Draft() }
        set { drafts[key] = newValue }
    }

    func markStale(_ key: Key) {
        drafts[key]?.confirmation = nil
    }

    func discard(_ key: Key) {
        guard drafts[key]?.isSubmitting != true, drafts[key]?.isUncertain != true else { return }
        drafts.removeValue(forKey: key)
        targets.removeValue(forKey: key)
    }

    func hasPending(for identity: PullRequestIdentity) -> Bool {
        hasDirtyDrafts(for: identity) || hasInFlightWrites(for: identity) || hasUncertainWrites(for: identity)
    }

    func hasDirtyDrafts(for identity: PullRequestIdentity? = nil) -> Bool {
        drafts.contains { (identity == nil || $0.key.identity == identity) && $0.value.hasContent }
    }

    func hasInFlightWrites(for identity: PullRequestIdentity? = nil) -> Bool {
        drafts.contains { (identity == nil || $0.key.identity == identity) && $0.value.isSubmitting }
    }

    func hasUncertainWrites(for identity: PullRequestIdentity? = nil) -> Bool {
        drafts.contains { (identity == nil || $0.key.identity == identity) && $0.value.isUncertain }
    }

    func blocksSubmission(for key: Key) -> Bool {
        drafts.contains { other, draft in
            other.conflictsWithSubmission(key) && (draft.isSubmitting || draft.isUncertain)
        }
    }

    func discardDrafts(for identity: PullRequestIdentity) {
        guard !hasInFlightWrites(for: identity) else { return }
        for key in Array(drafts.keys) where key.identity == identity {
            if let draft = drafts[key], draft.isUncertain {
                drafts[key] = Draft(
                    verdict: draft.verdict,
                    message: String(localized: "The previous review needs verification on GitHub."),
                    isUncertain: true
                )
            } else {
                discard(key)
            }
        }
    }
}
