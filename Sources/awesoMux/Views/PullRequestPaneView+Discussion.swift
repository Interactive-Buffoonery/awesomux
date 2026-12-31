import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension PullRequestPaneView {
    func updateDetailDemand() {
        guard isVisible, let feed = currentFeed else { return }
        if scope != .pullRequest {
            feed.setDetailDemand(.none, for: viewer)
        } else if discussionExpanded {
            feed.setDetailDemand(checksExpanded ? [.discussion, .checks] : .discussion, for: viewer)
        } else if checksExpanded {
            feed.setDetailDemand(.checks, for: viewer)
        } else {
            feed.setDetailDemand(.none, for: viewer)
        }
    }

    func checksSection(_ feed: PullRequestFeed, _ summary: PullRequestSummary) -> some View {
        DisclosureGroup(isExpanded: $checksExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                if let problem = feed.checksProblem {
                    Text(problemDetail(problem))
                        .awFont(AwFont.Interface.meta)
                        .foregroundStyle(Color.awesoMux.railText)
                }
                ForEach(feed.checks) { check in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(check.name).fixedSize(horizontal: false, vertical: true)
                            Text(checkLabel(check.conclusion ?? check.status))
                                .awFont(AwFont.Interface.meta)
                                .foregroundStyle(Color.awesoMux.railText)
                        }
                        Spacer(minLength: 0)
                        if let url = check.url {
                            Button {
                                openURL(url)
                            } label: {
                                Image(systemName: "arrow.up.right.square")
                            }
                            .awButtonStyle(.link)
                            .accessibilityLabel(Text("Open \(check.name) in browser"))
                        }
                    }
                }
                if feed.isLoadingChecks {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading checks")
                } else if feed.checksProblem != nil {
                    Button("Retry checks") { feed.reloadChecks() }.awButtonStyle(.link)
                } else if feed.hasMoreChecks {
                    Button(feed.checks.isEmpty ? "Load checks" : "Load more checks") { feed.loadMoreChecks() }
                        .awButtonStyle(.link)
                } else if feed.checks.isEmpty {
                    Text("No checks reported").foregroundStyle(Color.awesoMux.railText)
                }
            }
            .awFont(AwFont.Interface.body)
            .padding(.top, 10)
        } label: {
            checksHeading(summary)
        }
        .padding(.vertical, 11)
        .onChange(of: checksExpanded) { _, expanded in
            updateDetailDemand()
            if expanded, feed.checks.isEmpty, feed.hasMoreChecks { feed.loadMoreChecks() }
        }
    }

    private func checksHeading(_ summary: PullRequestSummary) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                Text("Checks").awFont(AwFont.Interface.label)
                Spacer(minLength: 8)
                checkSummary(summary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Checks").awFont(AwFont.Interface.label)
                checkSummary(summary)
            }
        }
    }

    @ViewBuilder
    func checkSummary(_ summary: PullRequestSummary) -> some View {
        let oid = summary.headOID
        if let status = summary.checkStatus {
            Text("\(checkLabel(status)) on \(String(oid.prefix(8)))")
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.railText)
                .fixedSize()
        } else {
            Text(String(oid.prefix(8)))
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.railText)
        }
    }

    func checkLabel(_ status: String) -> String {
        switch status.uppercased() {
        case "SUCCESS": String(localized: "Passed")
        case "FAILURE", "ERROR": String(localized: "Failed")
        case "PENDING", "EXPECTED", "QUEUED", "IN_PROGRESS", "REQUESTED", "WAITING": String(localized: "Pending")
        case "SKIPPED": String(localized: "Skipped")
        case "CANCELLED": String(localized: "Cancelled")
        case "NEUTRAL": String(localized: "Neutral")
        case "TIMED_OUT": String(localized: "Timed out")
        case "ACTION_REQUIRED": String(localized: "Action required")
        default: status.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    func discussionSection(_ feed: PullRequestFeed) -> some View {
        DisclosureGroup(isExpanded: $discussionExpanded) {
            VStack(alignment: .leading, spacing: 9) {
                if let problem = feed.discussionProblem {
                    Text(problemDetail(problem))
                        .awFont(AwFont.Interface.meta)
                        .foregroundStyle(Color.awesoMux.railText)
                }
                if !feed.discussion.reviewThreadsAvailable {
                    Text("Open the pull request in your browser to see review threads.")
                        .awFont(AwFont.Interface.meta)
                        .foregroundStyle(Color.awesoMux.railText)
                }
                let comments = feed.discussion.comments + feed.discussion.reviews.map(\.comment)
                ForEach(comments.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }) { entry in
                    commentCard(entry, canQuote: feed.discussion.comments.contains { $0.id == entry.id })
                }
                reviewThreads(feed)
                if feed.isLoadingDiscussion {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading discussion")
                } else if feed.discussionProblem != nil {
                    Button("Retry discussion") { feed.reloadDiscussion() }.awButtonStyle(.link, wraps: true)
                } else if feed.hasMoreDiscussion {
                    let loaded = !comments.isEmpty || !feed.discussion.threads.isEmpty
                    Button(loaded ? "Load more discussion" : "Load discussion") { feed.loadMoreDiscussion() }
                        .awButtonStyle(.link, wraps: true)
                } else if comments.isEmpty, feed.discussion.threads.isEmpty {
                    Text("No comments").awFont(AwFont.Interface.body).foregroundStyle(Color.awesoMux.railText)
                }
            }
            .padding(.top, 10)
        } label: {
            ForgeDiscussionHeading(
                count: feed.discussion.threads.count + feed.discussion.comments.count + feed.discussion.reviews.count
            )
        }
        .padding(.vertical, 11)
        .onChange(of: discussionExpanded) { _, expanded in
            updateDetailDemand()
            if expanded, feed.hasMoreDiscussion, feed.discussion == PullRequestDiscussion() {
                feed.loadMoreDiscussion()
            }
        }
    }

    @ViewBuilder
    private func reviewThreads(_ feed: PullRequestFeed) -> some View {
        if let conversation {
            ForEach(feed.discussion.threads) { thread in
                let jump = feed.summary.flatMap { exactReviewJump(thread, summary: $0) }
                PullRequestReviewThreadCard(
                    context: conversation, threadID: thread.id,
                    onJumpToChange: jump.map { jump in
                        {
                            show(.changes, jump: jump)
                        }
                    }
                )
            }
            newComment(conversation)
        }
    }

    private func exactReviewJump(
        _ thread: PullRequestReviewThread, summary: PullRequestSummary
    ) -> PublishedChangesView.ReviewJump? {
        guard !thread.isOutdated, thread.commitOID == summary.headOID,
            let line = thread.line, line > 0,
            ["LEFT", "RIGHT"].contains(thread.diffSide), !thread.path.isEmpty
        else { return nil }
        let side: UnifiedPatch.Side = thread.diffSide == "LEFT" ? .old : .new
        let request = UnifiedPatchView.JumpRequest(location: .init(path: thread.path, side: side, line: line))
        return PublishedChangesView.ReviewJump(
            base: summary.baseOID.lowercased(), head: summary.headOID.lowercased(),
            request: request, providerURL: thread.comments.first?.url
        )
    }

    func commentCard(_ comment: PullRequestComment, canQuote: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            PullRequestConversationCommentBody(comment: comment, host: identity?.host)
            if canQuote, let conversation {
                let key = conversation.key(.comment(quotedCommentID: comment.id))
                if conversation.drafts[key] != nil {
                    PullRequestConversationComposer(
                        context: conversation, key: key,
                        title: String(localized: "Quoted reply Markdown"),
                        submitLabel: String(localized: "Post Comment"),
                        allowEmpty: false
                    ) { .comment(body: $0.text) }
                } else if conversation.credentialGeneration != nil {
                    Button(String(localized: "Quote Reply")) {
                        let quote =
                            comment.body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                            .map { "> " + $0 }.joined(separator: "\n") + "\n\n"
                        conversation.open(key, text: quote)
                    }
                    .awButtonStyle(.link, wraps: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.awesoMux.surface.chrome, in: RoundedRectangle(cornerRadius: AwRadius.button))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.button)
                .strokeBorder(Color.awesoMux.border2)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    func newComment(_ conversation: PullRequestConversationContext) -> some View {
        let key = conversation.key(.comment(quotedCommentID: nil))
        if conversation.drafts[key] != nil {
            PullRequestConversationComposer(
                context: conversation, key: key,
                title: String(localized: "Conversation comment Markdown"),
                submitLabel: String(localized: "Post Comment"),
                allowEmpty: false
            ) { .comment(body: $0.text) }
        } else if conversation.credentialGeneration != nil {
            Button(String(localized: "Add Comment")) { conversation.open(key) }
                .awButtonStyle(.link, wraps: true)
        }
    }

    func statusBanner(_ problem: ForgeError, lastUpdated: Date?) -> some View {
        ForgeReadStatusBanner(title: problemTitle(problem), detail: problemDetail(problem), lastUpdated: lastUpdated)
    }

    func connectionProblem(_ problem: ForgeError?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(problem.map(problemTitle) ?? String(localized: "Source Control connection unavailable"))
                    .awFont(AwFont.Interface.sectionHead)
                    .accessibilityAddTraits(.isHeader)
                if let identity {
                    Text("Verify the connection for @\(identity.accountLogin) on \(identity.host) to see this pull request.")
                        .awFont(AwFont.Interface.body)
                        .foregroundStyle(Color.awesoMux.railText)
                }
                HStack {
                    Button("Open Settings", action: openSourceControlSettings)
                        .awButtonStyle(.primary)
                    if let currentFeed {
                        Button("Try Again") { currentFeed.refresh() }
                            .awButtonStyle(.link)
                            .disabled(currentFeed.isRefreshing)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(AwSpacing.panelPadding)
        }
    }

    func requiresSettings(_ problem: ForgeError?) -> Bool {
        switch problem {
        case .authenticationRequired, .accountMismatch, .profileChanged: true
        default: false
        }
    }

    func problemTitle(_ problem: ForgeError) -> String {
        switch problem {
        case .accountMismatch: String(localized: "Account mismatch")
        case .authenticationRequired: String(localized: "Sign in required")
        case .profileChanged: String(localized: "Source Control connection changed")
        case .paused(.providerThrottle, _), .providerStatus(429): String(localized: "GitHub asked us to wait")
        case .paused(.offline, _), .offline: String(localized: "Offline")
        case .paused: String(localized: "Updates paused")
        case .notFound: String(localized: "Pull request unavailable")
        case .forbidden: String(localized: "Access denied")
        default: String(localized: "Unable to refresh pull request")
        }
    }

    func problemDetail(_ problem: ForgeError) -> String {
        if let retry = ForgeReadStatusBanner.retryDetail(problem) { return retry }
        switch problem {
        case .offline, .paused(.offline, _):
            return String(localized: "Reconnect to refresh this pull request.")
        case .notFound:
            return String(localized: "This connection cannot access the pull request.")
        case .forbidden:
            return String(localized: "The signed-in account lacks permission for this request.")
        case .responseTooLarge:
            return String(localized: "Open the pull request in your browser to read the complete response.")
        case .automaticDisabled:
            return String(localized: "Refresh manually to check for updates.")
        default:
            return String(localized: "Try refreshing the pull request.")
        }
    }
}
