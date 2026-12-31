import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension IssuePaneView {
    func issue(_ entry: IssueReader.Entry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            AgentActionFlowLayout(spacing: 6) {
                let closed = entry.state == "closed"
                AwPill(
                    closed
                        ? String(localized: "Closed", comment: "GitHub issue state")
                        : String(localized: "Open", comment: "GitHub issue state"),
                    state: closed ? .idle : .output,
                    baseSurface: Color.awesoMux.surface.chrome
                )
                ForEach(entry.labels.indices, id: \.self) { index in
                    AwPill(entry.labels[index].name)
                }
            }
            Text(entry.title)
                .awFont(AwFont.Interface.sectionHead)
                .accessibilityAddTraits(.isHeader)
                .textSelection(.enabled)
            author(entry.user, at: entry.createdAt)
            markdown(entry.body, limit: IssueReader.maximumBodyLength)
        }
    }

    func discussion(_ entry: IssueReader.Entry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(model.comments) { comment in
                VStack(alignment: .leading, spacing: 5) {
                    author(comment.user, at: comment.createdAt)
                    markdown(comment.body, limit: IssueReader.maximumCommentLength)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let problem = model.discussionProblem {
                ForgeReadStatusBanner(title: title(for: problem), detail: detail(for: problem), lastUpdated: model.loadedAt)
                Button(String(localized: "Try Again", comment: "Retry loading issue comments")) {
                    load = Load(fresh: true, comments: true)
                }
                .awButtonStyle(.link)
                .disabled(model.request != nil)
            } else if model.request != nil, model.moreComments {
                loading
            } else if model.moreComments, entry.comments > 0 {
                Button(
                    model.page == 0
                        ? String(localized: "Load discussion", comment: "Load the first page of issue comments")
                        : String(localized: "Load more discussion", comment: "Load the next page of issue comments")
                ) {
                    load = Load(comments: true)
                }
                .awButtonStyle(.link)
            } else if model.comments.isEmpty {
                Text(String(localized: "No comments", comment: "An issue has no comments")).awFont(AwFont.Interface.body)
            } else if model.page == IssueReader.maximumPages, model.comments.count < entry.comments {
                shortened
            }
        }
        .padding(.top, 10)
    }

    var loading: some View {
        ProgressView().controlSize(.small)
            .accessibilityLabel(String(localized: "Loading issue", comment: "GitHub issue loading indicator"))
    }

    private var shortened: some View {
        Text(String(localized: "Content shortened. Open on GitHub to read the rest.", comment: "Issue exceeded a display limit"))
            .awFont(AwFont.Interface.meta)
            .foregroundStyle(Color.awesoMux.railText)
    }

    @ViewBuilder private func markdown(_ body: String?, limit: Int) -> some View {
        if let body, !body.isEmpty {
            let prefix = body.prefix(limit)
            PullRequestMarkdown(source: String(prefix), trustedHost: model.identity.host)
            if prefix.endIndex != body.endIndex { shortened }
        }
    }

    private func author(_ user: IssueReader.Author?, at date: Date) -> some View {
        let name = user?.login ?? String(localized: "Unknown author", comment: "The provider returned no author")
        return HStack {
            Text(name)
            Text(date, style: .relative)
                .accessibilityLabel(date.formatted())
        }
        .awFont(AwFont.Interface.meta)
        .foregroundStyle(Color.awesoMux.railText)
        .accessibilityElement(children: .combine)
    }

    private var restoreTarget: IssueViewPosition { refreshPosition ?? savedPosition }

    var restorePage: Int {
        min(restoreTarget.discussionPage ?? 0, IssueReader.maximumPages)
    }

    func restorePosition() {
        guard credentialChecked, let entry = model.entry, !restoredOffset else { return }
        if model.discussionExpanded, entry.comments > 0, model.moreComments, model.page < restorePage { return }
        restoredOffset = true
        if restoreTarget.offset > 0 {
            offset = restoreTarget.offset
            position.scrollTo(y: restoreTarget.offset)
        }
    }

    func persistPosition() {
        if restoredOffset, credentialChecked, model.entry != nil {
            savePosition(IssueViewPosition(offset: offset, discussionPage: model.discussionExpanded ? model.page : nil))
        }
    }

    func openSettings() {
        NotificationCenter.default.post(name: .openSourceControlSettings, object: model.identity.host)
    }

    func fetch(_ load: Load, profile: SourceControlProfile) async {
        model.request = load.id
        defer {
            if model.request == load.id { model.request = nil }
            if self.load == load, !Task.isCancelled { self.load = nil }
        }
        let reader = IssueReader(identity: model.identity, profile: profile)
        do {
            if load.comments {
                try await fetchComments(reader: reader, load: load, profile: profile)
            } else {
                try await fetchIssue(reader: reader, load: load, profile: profile)
            }
        } catch {
            guard !Task.isCancelled, self.profile == profile, model.request == load.id else { return }
            let problem = error as? ForgeError ?? .invalidRequest
            if load.comments, keepsContent(problem) {
                model.discussionProblem = problem
            } else {
                if !keepsContent(problem) { model.clear() }
                model.problem = problem
            }
            credentialChecked = true
        }
    }

    private func fetchComments(reader: IssueReader, load: Load, profile: SourceControlProfile) async throws {
        guard let generation = model.credential, model.moreComments else { return }
        let page = model.page + 1
        let comments = try await reader.comments(
            page: page, generation: generation, fresh: load.fresh || model.refreshed, intent: load.intent)
        guard await canPublish(load, profile: profile, generation: generation) else { return }
        let existing = Set(model.comments.map(\.id))
        model.comments += comments.filter { !existing.contains($0.id) }
        model.page = page
        model.moreComments =
            comments.count == IssueReader.pageSize && page < IssueReader.maximumPages
            && model.comments.count < (model.entry?.comments ?? 0)
        model.discussionProblem = nil
        if !restoredOffset, model.discussionExpanded, model.moreComments, page < restorePage {
            self.load = Load(comments: true, intent: load.intent)
        }
    }

    private func fetchIssue(reader: IssueReader, load: Load, profile: SourceControlProfile) async throws {
        let (result, generation) = try await reader.read(fresh: load.fresh, intent: load.intent)
        guard await canPublish(load, profile: profile, generation: generation) else { return }
        if restoredOffset {
            persistPosition()
            // A token change or failed read clears the content first. The saved position still has the place.
            refreshPosition =
                model.entry == nil
                ? nil
                : IssueViewPosition(offset: offset, discussionPage: model.discussionExpanded ? model.page : nil)
            restoredOffset = false
        }
        model.clear()
        model.refreshed = load.fresh
        model.credential = generation
        model.problem = nil
        credentialChecked = true
        switch result {
        case .transferred(let destination):
            model.destination = destination
        case .pullRequest(let identity):
            onPullRequest(identity)
        case .issue(let entry):
            if !restoredOffset, restoreTarget.discussionPage != nil {
                model.discussionExpanded = true
            }
            model.entry = entry
            model.loadedAt = .now
            if model.discussionExpanded, entry.comments > 0 {
                self.load = Load(fresh: load.fresh, comments: true, intent: load.intent)
            }
        }
    }

    private func canPublish(_ load: Load, profile: SourceControlProfile, generation: UUID) async -> Bool {
        let current = await ForgeClient.shared.currentCredentialGeneration(for: profile)
        return model.accepts(request: load.id, replyCredential: generation, currentCredential: current)
            && self.profile == profile && !Task.isCancelled
    }

    private func keepsContent(_ problem: ForgeError) -> Bool {
        switch problem {
        case .paused, .offline, .transportFailure, .providerStatus(429), .providerStatus(500...599): true
        default: false
        }
    }

    func needsSettings(_ problem: ForgeError) -> Bool {
        switch problem {
        case .authenticationRequired, .accountMismatch, .profileChanged: true
        default: false
        }
    }

    func title(for problem: ForgeError) -> String {
        switch problem {
        case .offline, .paused(.offline, _): String(localized: "Offline", comment: "GitHub connection is offline")
        case .paused(.providerThrottle, _), .providerStatus(429):
            String(localized: "GitHub asked us to wait", comment: "GitHub rate-limited an issue request")
        case .paused: String(localized: "Updates paused", comment: "GitHub request budget paused")
        default: String(localized: "Issue unavailable", comment: "Issue could not be loaded")
        }
    }

    func detail(for problem: ForgeError) -> String {
        if let retry = ForgeReadStatusBanner.retryDetail(problem) { return retry }
        if needsSettings(problem) {
            return String(localized: "Verify this issue’s account in Source Control.", comment: "The bound account could not be verified")
        }
        switch problem {
        case .notFound, .forbidden, .providerStatus(410), .providerStatus(451):
            return String(
                localized: "This connection can’t access the issue.", comment: "The issue may be private, deleted, or inaccessible")
        case .responseTooLarge:
            return String(
                localized: "Open on GitHub to read the complete response.", comment: "The issue response exceeded the app’s read limit")
        default:
            return String(localized: "Try refreshing the issue.", comment: "An issue request failed")
        }
    }
}
