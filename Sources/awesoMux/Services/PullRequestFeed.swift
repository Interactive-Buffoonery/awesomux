import AppKit
import AwesoMuxCore
import Foundation
import Observation

@MainActor
@Observable
final class PullRequestFeed {
    struct DetailDemand: OptionSet {
        let rawValue: UInt8
        static let none: Self = []
        static let checks = Self(rawValue: 1)
        static let discussion = Self(rawValue: 2)
    }

    struct Key: Hashable {
        let repository: ForgeRepository
        let number: Int
    }

    static let coordinator = Scheduler()

    static func acquire(_ repository: ForgeRepository, number: Int) -> PullRequestFeed {
        coordinator.acquire(Key(repository: repository, number: number))
    }

    static func connectivityRestored() {
        coordinator.connectivityRestored()
    }

    let repository: ForgeRepository
    let number: Int
    var summary: PullRequestSummary?
    var checks: [PullRequestCheck] = []
    var discussion = PullRequestDiscussion()
    var problem: ForgeError?
    var checksProblem: ForgeError?
    var discussionProblem: ForgeError?
    var lastUpdated: Date?
    var isRefreshing = false
    var isLoadingChecks = false
    var isLoadingDiscussion = false
    var explicitRefreshCompletion = UUID()
    var verifiedCredentialGeneration: UUID?

    var hasMoreChecks: Bool { !checksLoaded || checksCursor != nil }
    var hasMoreDiscussion: Bool { !discussionLoaded || discussionCursors?.hasMore == true }

    @ObservationIgnored let reader: PullRequestReader
    @ObservationIgnored var viewers: Set<UUID> = []
    @ObservationIgnored var detailDemand: [UUID: DetailDemand] = [:]
    @ObservationIgnored var lastActivity: Date?
    @ObservationIgnored private var lastChange = Date()
    @ObservationIgnored private var lastProbe: Date?
    @ObservationIgnored var nextAutomatic: Date?
    @ObservationIgnored var pendingExplicit = false
    @ObservationIgnored var explicitReadInFlight = false
    @ObservationIgnored var pendingPush = false
    @ObservationIgnored var suspended = false
    @ObservationIgnored var transientFailures = 0
    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored var checksTask: Task<Void, Never>?
    @ObservationIgnored var discussionTask: Task<Void, Never>?
    @ObservationIgnored var automaticChecks = false
    @ObservationIgnored var automaticDiscussion = false
    @ObservationIgnored var generation = UUID()
    @ObservationIgnored var bodyMarker: String?
    @ObservationIgnored private var bodyWrite = UUID()
    @ObservationIgnored var checksMarker: String?
    @ObservationIgnored var discussionMarker: String?
    @ObservationIgnored var lastChecksRead: Date?
    @ObservationIgnored var lastDiscussionRead: Date?
    var checksCursor: String?
    @ObservationIgnored var latestCommentPageIDs: Set<String> = []
    var discussionCursors: PullRequestReader.Cursors?
    var checksLoaded = false
    var discussionLoaded = false

    init(key: Key) {
        repository = key.repository
        number = key.number
        reader = PullRequestReader(repository: key.repository, number: key.number)
    }

    func setVisible(_ visible: Bool, for viewer: UUID) {
        if visible {
            let wasHidden = viewers.isEmpty
            guard viewers.insert(viewer).inserted else { return }
            lastActivity = Date()
            if wasHidden {
                Self.coordinator.releaseRetention(of: self)
                scheduleFocus()
            }
        } else {
            guard viewers.remove(viewer) != nil else { return }
            detailDemand.removeValue(forKey: viewer)
            cancelUndemandedDetails()
            if viewers.isEmpty {
                pendingExplicit = false
                pendingPush = false
                cancelReads()
                Self.coordinator.retainHidden(self)
            }
        }
        Self.coordinator.arm()
    }

    func opened() {
        guard problem != nil || (lastUpdated.map({ Date().timeIntervalSince($0) >= 60 }) ?? true) else {
            explicitRefreshCompletion = UUID()
            return
        }
        refresh()
    }

    func setDetailDemand(_ demand: DetailDemand, for viewer: UUID) {
        if viewers.contains(viewer) {
            detailDemand[viewer] = demand
            cancelUndemandedDetails()
        }
    }

    private func cancelUndemandedDetails() {
        if automaticChecks && !detailDemand.values.contains(where: { $0.contains(.checks) }) {
            checksTask?.cancel()
        }
        if automaticDiscussion && !detailDemand.values.contains(where: { $0.contains(.discussion) }) {
            discussionTask?.cancel()
        }
    }

    func noteActivity() {
        guard !viewers.isEmpty else { return }
        let wasIdle = isIdle
        lastActivity = Date()
        if wasIdle { scheduleFocus() }
        Self.coordinator.arm()
    }

    var hasVisibleViewers: Bool { !viewers.isEmpty }

    func refresh() {
        guard hasVisibleViewers else { return }
        noteActivity()
        guard !explicitReadInFlight, !pendingExplicit else { return }
        pendingExplicit = true
        Self.coordinator.arm()
    }

    func confirmedPush() {
        guard permitsAutomatic, Self.coordinator.foreground else { return }
        pendingPush = true
        Self.coordinator.arm()
    }

    func loadMoreChecks() {
        noteActivity()
        loadChecks(reset: false)
    }

    func reloadChecks() {
        noteActivity()
        loadChecks(reset: true)
    }

    func loadMoreDiscussion() {
        noteActivity()
        loadDiscussion(reset: false)
    }

    func reloadDiscussion() {
        noteActivity()
        loadDiscussion(reset: true)
    }

    func loadMoreComments(in threadID: String) {
        noteActivity()
        guard canReadDetails, !isLoadingDiscussion, let snapshot = summary,
            let index = discussion.threads.firstIndex(where: { $0.id == threadID }),
            let cursor = discussion.threads[index].commentCursor
        else { return }
        isLoadingDiscussion = true
        let generation = generation
        discussionTask = Task {
            defer { finishDiscussion(generation: generation) }
            do {
                let result = try await reader.threadComments(
                    prID: snapshot.id, threadID: threadID, after: cursor, intent: .explicit
                )
                guard matchesDetail(result.credentialGeneration, generation: generation, summary: snapshot),
                    let index = discussion.threads.firstIndex(where: {
                        $0.id == threadID && $0.commentCursor == cursor
                    })
                else { return }
                discussion.threads[index].comments = combine(
                    discussion.threads[index].comments, result.value.0
                )
                discussion.threads[index].commentCursor = result.value.1
                discussionProblem = nil
            } catch {
                if self.generation == generation, !Task.isCancelled {
                    discussionProblem = recordDetailFailure(error)
                }
            }
        }
        Self.coordinator.arm()
    }

    func applyConversationUpdate(
        _ update: PullRequestConversationUpdate, identity: PullRequestIdentity,
        credentialGeneration: UUID, pullRequestID: String, repositoryID: String
    ) {
        let profile = repository.profile
        guard profile.id == identity.profileID, profile.host == identity.host,
            profile.expectedAccount?.id == identity.accountID,
            profile.expectedAccount?.login.caseInsensitiveCompare(identity.accountLogin) == .orderedSame,
            repository.slug.lowercased() == identity.repository, number == identity.number,
            verifiedCredentialGeneration == credentialGeneration, summary?.id == pullRequestID,
            summary?.repositoryID == repositoryID
        else { return }

        switch update {
        case .description(let body):
            bodyWrite = UUID()
            summary?.body = body
            bodyMarker = nil
        case .comment(let comment):
            discussionTask?.cancel()
            applyComment(comment)
            discussionProblem = nil
        case .reply(let threadID, let comment):
            guard let index = discussion.threads.firstIndex(where: { $0.id == threadID }) else { return }
            discussionTask?.cancel()
            discussion.threads[index].comments = replacePage(discussion.threads[index].comments, with: [comment])
            discussionProblem = nil
        case .thread(let threadID, let resolved, let viewerCanResolve, let viewerCanUnresolve):
            guard let index = discussion.threads.firstIndex(where: { $0.id == threadID }) else { return }
            discussionTask?.cancel()
            discussion.threads[index].isResolved = resolved
            discussion.threads[index].viewerCanResolve = viewerCanResolve
            discussion.threads[index].viewerCanUnresolve = viewerCanUnresolve
            discussionProblem = nil
        }
    }

    func applyComment(_ comment: PullRequestComment) {
        discussion.comments = replacePage(discussion.comments, with: [comment])
    }

    var canReadDetails: Bool {
        !viewers.isEmpty && Self.coordinator.foreground && verifiedCredentialGeneration != nil
    }
}

extension PullRequestFeed {
    var isIdle: Bool {
        lastActivity.map { Date().timeIntervalSince($0) >= 360 } ?? true
    }

    private var permitsAutomatic: Bool {
        !viewers.isEmpty && !isIdle && !suspended && repository.profile.automatic
            && (summary == nil || summary?.state == .open)
    }

    private var minimumNext: Date { lastProbe?.addingTimeInterval(10) ?? .distantPast }

    var due: Date? {
        guard !viewers.isEmpty, !isIdle, task == nil else { return nil }
        let pause: Date
        if case .paused(_, let until) = problem { pause = until ?? .distantPast } else { pause = .distantPast }
        if pendingExplicit || (pendingPush && permitsAutomatic) { return max(pause, minimumNext) }
        guard permitsAutomatic, let nextAutomatic, let lastActivity else { return nil }
        let next = max(minimumNext, nextAutomatic, pause)
        return next < lastActivity.addingTimeInterval(360) ? next : nil
    }

    func scheduleFocus() {
        guard permitsAutomatic, transientFailures == 0 else { return }
        let freshUntil = lastUpdated?.addingTimeInterval(60) ?? .distantPast
        nextAutomatic = min(nextAutomatic ?? .distantFuture, max(.now, freshUntil))
    }

    func refreshSummary() {
        let intent: ForgeIntent = pendingExplicit ? .explicit : .automatic
        let forceDetails = pendingExplicit || pendingPush
        explicitReadInFlight = pendingExplicit
        pendingExplicit = false
        pendingPush = false
        lastProbe = .now
        isRefreshing = true
        let generation = generation
        let bodyWrite = bodyWrite
        task = Task {
            defer {
                if self.generation == generation {
                    task = nil
                    explicitReadInFlight = false
                    isRefreshing = false
                    Self.coordinator.arm()
                }
            }
            do {
                let old = summary
                let readBody = old?.body == nil || forceDetails || bodyMarker != old?.activityMarker
                let result = try await reader.summary(includeBody: readBody, intent: intent)
                try Task.checkCancellation()
                guard self.generation == generation else { return }
                if result.credentialGeneration != verifiedCredentialGeneration {
                    clearContent()
                    verifiedCredentialGeneration = result.credentialGeneration
                }
                guard let fresh = applySummary(result.value, bodyWrite: bodyWrite, intent: intent) else { return }
                let multiplier = await ForgeBudget.shared.automaticIntervalMultiplier(
                    host: repository.profile.host,
                    account: repository.profile.expectedAccount.map { String($0.id) }
                )
                guard self.generation == generation, !Task.isCancelled else { return }
                scheduleRefresh(after: fresh, multiplier: multiplier, intent: intent)
            } catch is CancellationError {
                return
            } catch {
                guard self.generation == generation, !Task.isCancelled else { return }
                recordSummaryFailure(error)
                if intent == .explicit, self.generation == generation { explicitRefreshCompletion = UUID() }
            }
        }
    }

    private func scheduleRefresh(after fresh: PullRequestSummary, multiplier: Int, intent: ForgeIntent) {
        let quiet = Date().timeIntervalSince(lastChange)
        let pendingChecks = ["PENDING", "EXPECTED"].contains(fresh.checkStatus ?? "")
        let interval: TimeInterval = pendingChecks ? (quiet >= 600 ? 120 : 60) : (quiet >= 1800 ? 600 : 300)
        let delay =
            bodyMarker != fresh.activityMarker && multiplier == 1
            ? 10 : interval * Double(multiplier)
        nextAutomatic = .now.addingTimeInterval(delay + Double.random(in: 0...3))
        if multiplier == 1 || intent == .explicit {
            revalidateVisibleDetails(summary: fresh, intent: intent)
        }
    }

    private func applySummary(_ value: PullRequestSummary, bodyWrite: UUID, intent: ForgeIntent) -> PullRequestSummary? {
        var fresh = value
        if self.bodyWrite != bodyWrite {
            fresh.body = summary?.body
        } else if fresh.body != nil {
            bodyMarker = fresh.activityMarker
        } else {
            fresh.body = summary?.body
        }
        if let summary, summary.id != fresh.id || summary.repositoryID != fresh.repositoryID {
            revoke(.notFound)
            return nil
        }
        if fresh.headOID != summary?.headOID {
            checks = []
            checksLoaded = false
            checksCursor = nil
        }
        if fresh != summary { lastChange = .now }
        summary = fresh
        lastUpdated = .now
        problem = nil
        if intent == .explicit {
            explicitReadInFlight = false
            explicitRefreshCompletion = UUID()
        }
        transientFailures = 0
        suspended = false
        return fresh
    }

    var idleDeadline: Date? {
        guard task != nil || checksTask != nil || discussionTask != nil else { return nil }
        return lastActivity?.addingTimeInterval(360)
    }

}
