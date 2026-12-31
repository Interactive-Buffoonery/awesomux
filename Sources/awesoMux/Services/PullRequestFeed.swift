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

    private struct Key: Hashable {
        let repository: ForgeRepository
        let number: Int
    }

    private static let coordinator = Scheduler()

    static func acquire(_ repository: ForgeRepository, number: Int) -> PullRequestFeed {
        coordinator.acquire(Key(repository: repository, number: number))
    }

    static func connectivityRestored() {
        coordinator.connectivityRestored()
    }

    let repository: ForgeRepository
    let number: Int
    private(set) var summary: PullRequestSummary?
    private(set) var checks: [PullRequestCheck] = []
    private(set) var discussion = PullRequestDiscussion()
    private(set) var problem: ForgeError?
    private(set) var checksProblem: ForgeError?
    private(set) var discussionProblem: ForgeError?
    private(set) var lastUpdated: Date?
    private(set) var isRefreshing = false
    private(set) var isLoadingChecks = false
    private(set) var isLoadingDiscussion = false
    private(set) var explicitRefreshCompletion = UUID()
    private(set) var verifiedCredentialGeneration: UUID?

    var hasMoreChecks: Bool { !checksLoaded || checksCursor != nil }
    var hasMoreDiscussion: Bool { !discussionLoaded || discussionCursors?.hasMore == true }

    @ObservationIgnored private let reader: PullRequestReader
    @ObservationIgnored private var viewers: Set<UUID> = []
    @ObservationIgnored private var detailDemand: [UUID: DetailDemand] = [:]
    @ObservationIgnored private var lastActivity: Date?
    @ObservationIgnored private var lastChange = Date()
    @ObservationIgnored private var lastProbe: Date?
    @ObservationIgnored private var nextAutomatic: Date?
    @ObservationIgnored private var pendingExplicit = false
    @ObservationIgnored private var explicitReadInFlight = false
    @ObservationIgnored private var pendingPush = false
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var transientFailures = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var checksTask: Task<Void, Never>?
    @ObservationIgnored private var discussionTask: Task<Void, Never>?
    @ObservationIgnored private var automaticChecks = false
    @ObservationIgnored private var automaticDiscussion = false
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var bodyMarker: String?
    @ObservationIgnored private var bodyWrite = UUID()
    @ObservationIgnored private var checksMarker: String?
    @ObservationIgnored private var discussionMarker: String?
    @ObservationIgnored private var lastChecksRead: Date?
    @ObservationIgnored private var lastDiscussionRead: Date?
    private var checksCursor: String?
    @ObservationIgnored private var latestCommentPageIDs: Set<String> = []
    private var discussionCursors: PullRequestReader.Cursors?
    private var checksLoaded = false
    private var discussionLoaded = false

    private init(key: Key) {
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

    private var canReadDetails: Bool {
        !viewers.isEmpty && Self.coordinator.foreground && verifiedCredentialGeneration != nil
    }
}

extension PullRequestFeed {
    private var isIdle: Bool {
        lastActivity.map { Date().timeIntervalSince($0) >= 360 } ?? true
    }

    private var permitsAutomatic: Bool {
        !viewers.isEmpty && !isIdle && !suspended && repository.profile.automatic
            && (summary == nil || summary?.state == .open)
    }

    private var minimumNext: Date { lastProbe?.addingTimeInterval(10) ?? .distantPast }

    private var due: Date? {
        guard !viewers.isEmpty, !isIdle, task == nil else { return nil }
        let pause: Date
        if case .paused(_, let until) = problem { pause = until ?? .distantPast } else { pause = .distantPast }
        if pendingExplicit || (pendingPush && permitsAutomatic) { return max(pause, minimumNext) }
        guard permitsAutomatic, let nextAutomatic, let lastActivity else { return nil }
        let next = max(minimumNext, nextAutomatic, pause)
        return next < lastActivity.addingTimeInterval(360) ? next : nil
    }

    private func scheduleFocus() {
        guard permitsAutomatic, transientFailures == 0 else { return }
        let freshUntil = lastUpdated?.addingTimeInterval(60) ?? .distantPast
        nextAutomatic = min(nextAutomatic ?? .distantFuture, max(.now, freshUntil))
    }

    private func refreshSummary() {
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
                var fresh = result.value
                if self.bodyWrite != bodyWrite {
                    fresh.body = summary?.body
                } else if fresh.body != nil {
                    bodyMarker = fresh.activityMarker
                } else {
                    fresh.body = summary?.body
                }
                if let summary, summary.id != fresh.id || summary.repositoryID != fresh.repositoryID {
                    revoke(.notFound)
                    return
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
                let multiplier = await ForgeBudget.shared.automaticIntervalMultiplier(
                    host: repository.profile.host,
                    account: repository.profile.expectedAccount.map { String($0.id) }
                )
                guard self.generation == generation, !Task.isCancelled else { return }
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
            } catch is CancellationError {
                return
            } catch {
                guard self.generation == generation, !Task.isCancelled else { return }
                recordSummaryFailure(error)
                if intent == .explicit, self.generation == generation { explicitRefreshCompletion = UUID() }
            }
        }
    }

    private func revalidateVisibleDetails(summary: PullRequestSummary, intent: ForgeIntent) {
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

    private func checksMarker(for summary: PullRequestSummary) -> String {
        "\(summary.headOID):\(summary.checkStatus ?? "")"
    }

    private func loadChecks(reset: Bool, intent: ForgeIntent = .explicit) {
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

    private func loadDiscussion(reset: Bool, intent: ForgeIntent = .explicit) {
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

    private func finishDiscussion(generation: UUID) {
        if self.generation == generation {
            isLoadingDiscussion = false
            automaticDiscussion = false
            discussionTask = nil
        }
    }
}

extension PullRequestFeed {
    private func matchesDetail(_ identity: UUID, generation: UUID, summary: PullRequestSummary) -> Bool {
        guard self.generation == generation, !Task.isCancelled else { return false }
        if identity != verifiedCredentialGeneration {
            revoke(.profileChanged)
            return false
        }
        return summary.id == self.summary?.id && summary.repositoryID == self.summary?.repositoryID
    }

    private func combine<Item: Identifiable>(_ current: [Item], _ additions: [Item]) -> [Item] {
        var seen = Set(current.map(\.id))
        return current + additions.filter { seen.insert($0.id).inserted }
    }

    private func replacePage<Item: Identifiable>(_ current: [Item], with page: [Item]) -> [Item] {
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

    private var idleDeadline: Date? {
        guard task != nil || checksTask != nil || discussionTask != nil else { return nil }
        return lastActivity?.addingTimeInterval(360)
    }

    private func recordDetailFailure(_ error: Error) -> ForgeError {
        let failure = error as? ForgeError ?? .transportFailure
        switch failure {
        case .accountMismatch, .authenticationRequired, .profileChanged:
            revoke(failure)
        default:
            break
        }
        return failure
    }

    private func recordSummaryFailure(_ error: Error) {
        let failure = recordDetailFailure(error)
        problem = failure
        switch failure {
        case .paused(let reason, let until):
            if reason == .offline || until == nil {
                suspended = true
            } else {
                nextAutomatic = until
            }
        case .forbidden, .notFound, .unsupported, .invalidRequest:
            revoke(failure)
        case .providerStatus(let status) where (400..<500).contains(status) && status != 408 && status != 429:
            revoke(failure)
        case .offline, .automaticDisabled, .accountMismatch, .authenticationRequired, .profileChanged:
            suspended = true
        default:
            transientFailures += 1
            if transientFailures > 5 {
                suspended = true
            } else {
                let delays: [TimeInterval] = [60, 120, 240, 480, 900]
                nextAutomatic = .now.addingTimeInterval(delays[transientFailures - 1] + Double.random(in: 0...3))
            }
        }
    }

    private func cancelReads(requeueExplicit: Bool = false) {
        if requeueExplicit && explicitReadInFlight { pendingExplicit = true }
        explicitReadInFlight = false
        generation = UUID()
        task?.cancel()
        checksTask?.cancel()
        discussionTask?.cancel()
        task = nil
        checksTask = nil
        discussionTask = nil
        isRefreshing = false
        isLoadingChecks = false
        isLoadingDiscussion = false
        automaticChecks = false
        automaticDiscussion = false
    }

    private func clearContent() {
        summary = nil
        lastUpdated = nil
        bodyMarker = nil
        checksMarker = nil
        discussionMarker = nil
        lastChecksRead = nil
        lastDiscussionRead = nil
        checks = []
        checksProblem = nil
        checksLoaded = false
        checksCursor = nil
        discussion = PullRequestDiscussion()
        discussionProblem = nil
        latestCommentPageIDs.removeAll()
        discussionCursors = nil
        discussionLoaded = false
    }

    private func revoke(_ failure: ForgeError) {
        if pendingExplicit || explicitReadInFlight { explicitRefreshCompletion = UUID() }
        pendingExplicit = false
        pendingPush = false
        nextAutomatic = nil
        cancelReads()
        clearContent()
        verifiedCredentialGeneration = nil
        problem = failure
        suspended = true
        Self.coordinator.releaseRetention(of: self)
    }

    private func discardHiddenContent() {
        clearContent()
        verifiedCredentialGeneration = nil
    }

    // Large discussions can span many pages. Keep normal tabs intact and skip heavy feeds.
    private var retainedSize: Int {
        let text = (summary?.body?.utf8.count ?? 0) + (summary?.title.utf8.count ?? 0)
        var size = text + 1024
        for check in checks {
            size += 256 + check.name.utf8.count + (check.url?.absoluteString.utf8.count ?? 0)
        }
        func commentSize(_ comment: PullRequestComment) -> Int {
            256 + comment.body.utf8.count + (comment.url?.absoluteString.utf8.count ?? 0)
        }
        for comment in discussion.comments { size += commentSize(comment) }
        for review in discussion.reviews { size += 256 + commentSize(review.comment) }
        for thread in discussion.threads {
            size += 512 + thread.path.utf8.count
            for comment in thread.comments { size += commentSize(comment) }
        }
        return size
    }
}

extension PullRequestFeed {
    private struct Entry {
        weak var feed: PullRequestFeed?
    }

    @MainActor
    private final class Scheduler {
        private var entries: [Key: Entry] = [:]
        private var hidden: [PullRequestFeed] = []
        private static let retainedCount = 6
        private static let retainedBytes = 2 * 1024 * 1024
        private var observers: [NSObjectProtocol] = []
        private let clock = ContinuousClock()
        private var timer: Task<Void, Never>?
        private var sleeping = false
        private var feeds: [PullRequestFeed] { entries.values.compactMap(\.feed) }

        var foreground: Bool { NSApp?.isActive == true && !sleeping }

        init() {
            let center = NotificationCenter.default
            let workspace = NSWorkspace.shared.notificationCenter
            observe(NSApplication.didBecomeActiveNotification, center: center) { owner, _ in
                owner.resume()
            }
            observe(NSApplication.didResignActiveNotification, center: center) { owner, _ in
                owner.stop()
            }
            observe(NSWorkspace.willSleepNotification, center: workspace) { owner, _ in
                owner.sleeping = true
                owner.stop()
            }
            observe(NSWorkspace.didWakeNotification, center: workspace) { owner, _ in
                owner.sleeping = false
                owner.resume()
            }
            observe(SourceControlProfiles.didChange, center: center) { owner, _ in
                for feed in owner.feeds where !SourceControlProfiles.shared.isCurrent(feed.repository.profile) {
                    feed.revoke(.profileChanged)
                }
                owner.arm()
            }
            observe(ForgeClient.identityDidChange, center: center) { owner, id in
                for feed in owner.feeds where feed.repository.profile.id == id {
                    guard let shownIdentity = feed.verifiedCredentialGeneration else { continue }
                    let current = await ForgeClient.shared.currentCredentialGeneration(for: feed.repository.profile)
                    if shownIdentity != current, feed.verifiedCredentialGeneration == shownIdentity {
                        feed.revoke(.profileChanged)
                    }
                }
                owner.arm()
            }
        }

        func acquire(_ key: Key) -> PullRequestFeed {
            if let feed = entries[key]?.feed { return feed }
            entries = entries.filter { $0.value.feed != nil }
            let feed = PullRequestFeed(key: key)
            entries[key] = Entry(feed: feed)
            return feed
        }

        func retainHidden(_ feed: PullRequestFeed) {
            guard feed.summary != nil, feed.verifiedCredentialGeneration != nil else { return }
            guard feed.retainedSize <= Self.retainedBytes else {
                feed.discardHiddenContent()
                return
            }
            hidden.append(feed)
            while hidden.count > Self.retainedCount || hidden.reduce(0, { $0 + $1.retainedSize }) > Self.retainedBytes {
                hidden.removeFirst().discardHiddenContent()
            }
        }

        func releaseRetention(of feed: PullRequestFeed) {
            hidden.removeAll { $0 === feed }
        }

        func arm() {
            timer?.cancel()
            timer = nil
            guard foreground,
                let date = (feeds.compactMap(\.due) + feeds.compactMap(\.idleDeadline)).min()
            else { return }
            timer = Task { [weak self, clock] in
                do {
                    try await clock.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
                    guard let self, foreground, !Task.isCancelled else { return }
                    for feed in feeds where (feed.idleDeadline ?? .distantFuture) <= .now {
                        feed.cancelReads()
                    }
                    for feed in feeds where (feed.due ?? .distantFuture) <= .now {
                        feed.refreshSummary()
                    }
                    arm()
                } catch is CancellationError {
                    return
                } catch {
                    return
                }
            }
        }

        func connectivityRestored() {
            for feed in feeds {
                switch feed.problem {
                case .offline, .transportFailure, .paused(.offline, _), .paused(.transientFailure, _):
                    feed.suspended = false
                    feed.transientFailures = 0
                    feed.scheduleFocus()
                default:
                    break
                }
            }
            arm()
        }

        private func stop() {
            timer?.cancel()
            timer = nil
            for feed in feeds { feed.cancelReads(requeueExplicit: true) }
        }

        private func resume() {
            for feed in feeds where !feed.viewers.isEmpty {
                if feed.pendingExplicit { feed.lastActivity = Date() }
                feed.scheduleFocus()
            }
            arm()
        }

        private func observe(
            _ notification: Notification.Name, center: NotificationCenter,
            _ action: @escaping @MainActor @Sendable (Scheduler, UUID?) async -> Void
        ) {
            observers.append(
                center.addObserver(forName: notification, object: nil, queue: .main) {
                    [weak self] note in
                    let id = note.object as? UUID
                    Task { @MainActor in
                        if let self { await action(self, id) }
                    }
                })
        }
    }
}
