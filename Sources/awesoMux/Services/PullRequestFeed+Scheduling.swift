import AppKit
import AwesoMuxCore
import Foundation
import Observation

extension PullRequestFeed {
    func recordSummaryFailure(_ error: Error) {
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

    func cancelReads(requeueExplicit: Bool = false) {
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

    func clearContent() {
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

    func revoke(_ failure: ForgeError) {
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
    final class Scheduler {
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
