import AppKit
import AwesoMuxCore
import Foundation
import Observation

extension PullRequestFeed {
    func revalidateVisibleDetails(summary: PullRequestSummary, intent: ForgeIntent) {
        guard !isIdle, summary.state == .open || intent == .explicit else { return }
        let now = Date()
        let marker = checksMarker(for: summary)
        if detailDemand.values.contains(where: { $0.contains(.checks) }),
            marker != checksMarker || now.timeIntervalSince(lastChecksRead ?? .distantPast) >= (intent == .explicit ? 10 : 300)
        {
            loadChecks(reset: true, intent: intent)
        }
        if detailDemand.values.contains(where: { $0.contains(.discussion) }),
            discussionMarker != summary.activityMarker
                || now.timeIntervalSince(lastDiscussionRead ?? .distantPast) >= (intent == .explicit ? 10 : 1800)
        {
            loadDiscussion(reset: true, intent: intent)
        }
    }

    func checksMarker(for summary: PullRequestSummary) -> String {
        "\(summary.headOID):\(summary.checkStatus ?? "")"
    }

    func loadChecks(reset: Bool, intent: ForgeIntent = .explicit) {
        guard canReadDetails, !isLoadingChecks, let snapshot = summary, reset || hasMoreChecks else { return }
        let cursor = reset ? nil : checksCursor
        let generation = generation
        isLoadingChecks = true
        automaticChecks = intent == .automatic
        checksTask = Task {
            defer {
                if self.generation == generation {
                    isLoadingChecks = false
                    automaticChecks = false
                    checksTask = nil
                }
            }
            do {
                let result = try await reader.checks(
                    id: snapshot.id, head: snapshot.headOID, cursor: cursor, intent: intent
                )
                guard matchesDetail(result.credentialGeneration, generation: generation, summary: snapshot),
                    snapshot.headOID == summary?.headOID
                else { return }
                if cursor != nil {
                    checks = combine(checks, result.value.checks)
                    checksCursor = result.value.cursor
                } else if intent == .automatic && checksLoaded {
                    checks = replacePage(checks, with: result.value.checks)
                    checksCursor = checksCursor ?? result.value.cursor
                } else {
                    checks = result.value.checks
                    checksCursor = result.value.cursor
                }
                checksLoaded = true
                lastChecksRead = .now
                checksMarker = checksMarker(for: snapshot)
                checksProblem = nil
            } catch {
                if self.generation == generation, !Task.isCancelled {
                    checksProblem = recordDetailFailure(error)
                }
            }
        }
        Self.coordinator.arm()
    }

    func loadDiscussion(reset: Bool, intent: ForgeIntent = .explicit) {
        guard canReadDetails, !isLoadingDiscussion, let snapshot = summary, reset || hasMoreDiscussion else { return }
        let cursors = reset ? nil : discussionCursors
        let generation = generation
        isLoadingDiscussion = true
        automaticDiscussion = intent == .automatic
        discussionTask = Task {
            defer { finishDiscussion(generation: generation) }
            do {
                let result = try await reader.discussion(id: snapshot.id, cursors: cursors, intent: intent)
                guard matchesDetail(result.credentialGeneration, generation: generation, summary: snapshot) else { return }
                applyDiscussionPage(result.value, loadingMore: cursors != nil, intent: intent)
                lastDiscussionRead = .now
                discussionMarker = snapshot.activityMarker
                discussionProblem = nil
            } catch {
                if self.generation == generation, !Task.isCancelled {
                    discussionProblem = recordDetailFailure(error)
                }
            }
        }
        Self.coordinator.arm()
    }

    func applyDiscussionPage(_ result: PullRequestReader.DiscussionPage, loadingMore: Bool, intent: ForgeIntent) {
        let page = result.discussion
        if loadingMore {
            discussion.comments = combine(page.comments, discussion.comments)
            discussion.reviews = combine(page.reviews, discussion.reviews)
            discussion.threads = combine(page.threads.map(keepingLoadedReplies), discussion.threads)
            discussionCursors = result.cursors
        } else if intent == .automatic && discussionLoaded {
            let fresh = result.cursors
            var merged = discussionCursors ?? fresh
            if !page.comments.isEmpty, latestCommentPageIDs.isDisjoint(with: page.comments.map(\.id)) {
                merged.comments = fresh.comments
            }
            if hasGap(discussion.reviews, before: page.reviews) { merged.reviews = fresh.reviews }
            if hasGap(discussion.threads, before: page.threads) { merged.threads = fresh.threads }
            discussionCursors = merged
            discussion.comments = replacePage(discussion.comments, with: page.comments)
            discussion.reviews = replacePage(discussion.reviews, with: page.reviews)
            for thread in page.threads {
                if let index = discussion.threads.firstIndex(where: { $0.id == thread.id }) {
                    discussion.threads[index] = keepingLoadedReplies(thread)
                } else {
                    discussion.threads.append(thread)
                }
            }
            discussion.reviewThreadsAvailable = page.reviewThreadsAvailable
        } else {
            discussion = page
            discussionCursors = result.cursors
        }
        // A locally posted comment can overlap the refresh without connecting the two pages.
        if !loadingMore { latestCommentPageIDs = Set(page.comments.map(\.id)) }
        discussionLoaded = true
    }

    func finishDiscussion(generation: UUID) {
        if self.generation == generation {
            isLoadingDiscussion = false
            automaticDiscussion = false
            discussionTask = nil
        }
    }
}

extension PullRequestFeed {
    func matchesDetail(_ identity: UUID, generation: UUID, summary: PullRequestSummary) -> Bool {
        guard self.generation == generation, !Task.isCancelled else { return false }
        if identity != verifiedCredentialGeneration {
            revoke(.profileChanged)
            return false
        }
        return summary.id == self.summary?.id && summary.repositoryID == self.summary?.repositoryID
    }

    func combine<Item: Identifiable>(_ current: [Item], _ additions: [Item]) -> [Item] {
        var seen = Set(current.map(\.id))
        return current + additions.filter { seen.insert($0.id).inserted }
    }

    func replacePage<Item: Identifiable>(_ current: [Item], with page: [Item]) -> [Item] {
        let replacements = Dictionary(page.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        return combine(current.map { replacements[$0.id] ?? $0 }, page)
    }

    /// A thread page with a cursor carries only the first replies, so keep any
    /// loaded beyond them. Without one it is complete and replaces the thread.
    private func keepingLoadedReplies(_ thread: PullRequestReviewThread) -> PullRequestReviewThread {
        guard thread.commentCursor != nil,
            let loaded = discussion.threads.first(where: { $0.id == thread.id })
        else { return thread }
        var fresh = thread
        fresh.comments = replacePage(loaded.comments, with: thread.comments)
        fresh.commentCursor = loaded.commentCursor ?? thread.commentCursor
        return fresh
    }

    /// The newest page shares nothing with what is loaded, so items between
    /// them may be missing and paging has to restart from that page.
    private func hasGap<Item: Identifiable>(_ current: [Item], before page: [Item]) -> Bool {
        !page.isEmpty && Set(current.map(\.id)).isDisjoint(with: page.map(\.id))
    }

    func recordDetailFailure(_ error: Error) -> ForgeError {
        let failure = error as? ForgeError ?? .transportFailure
        switch failure {
        case .accountMismatch, .authenticationRequired, .profileChanged:
            revoke(failure)
        default:
            break
        }
        return failure
    }

}
