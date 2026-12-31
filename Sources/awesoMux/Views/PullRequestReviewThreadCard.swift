import DesignSystem
import SwiftUI

/// The PR and published Changes panes use the same live thread and draft.
struct PullRequestReviewThreadCard: View {
    let context: PullRequestConversationContext
    let threadID: String
    var onJumpToChange: (() -> Void)?

    @Environment(\.openURL) private var openURL
    @Environment(\.pullRequestAgentHandoff) private var handoff

    var body: some View {
        if let thread = context.feed.discussion.threads.first(where: { $0.id == threadID }) {
            let revision = thread.originalCommitOID ?? thread.commitOID
            let reply = context.key(.reply(threadID: threadID), revision: revision)
            let resolution = context.key(.resolution(threadID: threadID), revision: revision)
            VStack(alignment: .leading, spacing: 8) {
                let location = thread.line ?? thread.originalLine
                Text(location.map { "\(thread.path):\($0)" } ?? thread.path)
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(Color.awesoMux.railText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if thread.isOutdated {
                    Text(String(localized: "Earlier revision"))
                        .awFont(AwFont.Interface.meta)
                        .foregroundStyle(Color.awesoMux.railText)
                }
                if thread.isResolved {
                    Label(String(localized: "Resolved"), systemImage: "checkmark.circle")
                        .awFont(AwFont.Interface.meta)
                        .foregroundStyle(Color.awesoMux.status.output)
                }
                if let onJumpToChange {
                    Button(String(localized: "Jump to Changed Line"), action: onJumpToChange)
                        .awButtonStyle(.link, wraps: true)
                } else if let url = thread.comments.first?.url {
                    Button(String(localized: "Open Thread in Browser")) { openURL(url) }
                        .awButtonStyle(.link, wraps: true)
                }
                ForEach(thread.comments) { comment in
                    PullRequestConversationCommentBody(comment: comment, host: context.pullRequest.host)
                }
                if thread.hasMoreComments {
                    Button(String(localized: "Load more replies")) { context.feed.loadMoreComments(in: thread.id) }
                        .awButtonStyle(.link, wraps: true)
                        .disabled(context.feed.isLoadingDiscussion)
                }
                if context.credentialGeneration != nil {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { actions(thread, reply: reply, resolution: resolution) }
                            .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 7) { actions(thread, reply: reply, resolution: resolution) }
                    }
                }
                if let handoff, let credentialGeneration = context.credentialGeneration,
                    let head = thread.isOutdated ? thread.originalCommitOID : thread.commitOID,
                    let line = thread.isOutdated ? thread.originalLine : thread.line,
                    !thread.comments.isEmpty
                {
                    let source = PullRequestAgentDraftSource(
                        identity: context.pullRequest, profile: context.feed.repository.profile,
                        credentialGeneration: credentialGeneration, head: head, path: thread.path, line: line,
                        threadID: thread.id, side: thread.diffSide, reviewText: thread.comments.map(\.body).joined(separator: "\n\n")
                    )
                    if source.prompt != nil {
                        Button(String(localized: "Draft for Agent")) { handoff.present(source) }
                            .awButtonStyle(.link, wraps: true)
                    }
                }
                PullRequestConversationFeedback(context: context, key: resolution, includesUncertain: false)
                if let generation = context.credentialGeneration, let attempt = context.drafts[resolution],
                    attempt.credentialGeneration != generation
                {
                    Button(String(localized: "Confirm @\(context.pullRequest.accountLogin) on \(context.pullRequest.host)")) {
                        context.drafts.confirmCredential(generation, for: resolution)
                    }
                    .awButtonStyle(.link, wraps: true)
                    .disabled(!context.drafts.canSend(attempt.phase))
                }
                if context.drafts[reply] != nil {
                    PullRequestConversationComposer(
                        context: context, key: reply,
                        title: String(localized: "Thread reply Markdown"),
                        submitLabel: String(localized: "Post Reply"),
                        allowEmpty: false,
                        canPost: thread.viewerCanReply
                    ) { .reply(thread: thread, body: $0.text) }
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
    }

    @ViewBuilder
    private func actions(
        _ thread: PullRequestReviewThread,
        reply: PullRequestConversationDrafts.Key,
        resolution: PullRequestConversationDrafts.Key
    ) -> some View {
        if thread.viewerCanReply, context.drafts[reply] == nil {
            Button(String(localized: "Reply")) { context.open(reply) }
                .awButtonStyle(.link, wraps: true)
        }

        if thread.isResolved ? thread.viewerCanUnresolve : thread.viewerCanResolve {
            Button(thread.isResolved ? String(localized: "Reopen Thread") : String(localized: "Resolve Thread")) {
                context.open(resolution)
                context.submit(resolution) { _ in .setThreadResolved(thread: thread, resolved: !thread.isResolved) }
            }
            .awButtonStyle(.link, wraps: true)
            .disabled(!canResolve(resolution))
            .help("Act as @\(context.pullRequest.accountLogin) on \(context.pullRequest.host)")
        }
    }

    private func canResolve(_ key: PullRequestConversationDrafts.Key) -> Bool {
        guard !context.drafts.hasInFlightWrites(for: context.pullRequest),
            context.uncertainKey == nil
        else { return false }
        guard let draft = context.drafts[key] else { return true }
        return context.drafts.canSend(draft.phase) && draft.credentialGeneration == context.credentialGeneration
    }
}

struct PullRequestConversationCommentBody: View {
    let comment: PullRequestComment
    let host: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(comment.author ?? String(localized: "Unknown author"))
                .awFont(AwFont.Interface.label)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            PullRequestMarkdown(source: comment.body, trustedHost: host)
        }
    }
}
