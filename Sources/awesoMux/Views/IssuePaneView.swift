import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

@MainActor
@Observable
final class IssuePresentation {
    let identity: IssueIdentity
    var entry: IssueReader.Entry?
    var comments: [IssueReader.Comment] = []
    var page = 0
    var moreComments = true
    var loadedAt: Date?
    var destination: URL?
    var problem: ForgeError?
    var discussionProblem: ForgeError?
    var credential: UUID?
    var discussionExpanded = false
    /// Pages after a refresh must not come from the read cache, which a fresh read leaves in place.
    var refreshed = false
    var request: UUID?
    @ObservationIgnored private var observations: [NSObjectProtocol] = []

    init(identity: IssueIdentity) {
        self.identity = identity
        guard let profileID = identity.account?.profileID else { return }
        let center = NotificationCenter.default
        observations = [
            center.addObserver(forName: SourceControlProfiles.didChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard IssueDocumentOpener.profile(for: identity) == nil else { return }
                    self?.revoke()
                }
            },
            center.addObserver(forName: ForgeClient.identityDidChange, object: nil, queue: .main) { [weak self] notification in
                guard notification.object as? UUID == profileID else { return }
                MainActor.assumeIsolated {
                    // Verifying a rotated token posts this mid-read. Leave the read running; it publishes only
                    // if its reply matches the credential that is current by then.
                    self?.clear()
                    self?.problem = .profileChanged
                }
            },
        ]
    }

    isolated deinit {
        for observation in observations { NotificationCenter.default.removeObserver(observation) }
    }

    func accepts(request: UUID, replyCredential: UUID, currentCredential: UUID?) -> Bool {
        self.request == request && currentCredential == replyCredential
    }

    func revoke() {
        clear()
        request = nil
    }

    func clear() {
        entry = nil
        comments = []
        page = 0
        moreComments = true
        loadedAt = nil
        destination = nil
        credential = nil
        discussionProblem = nil
    }
}

struct IssuePaneView: View {
    let model: IssuePresentation
    let savedPosition: IssueViewPosition
    let readerFocus: FocusState<Bool>.Binding
    /// False for a tab restored from a snapshot, which must honor the connection's refresh setting.
    let openedByUser: Bool
    let isVisible: Bool
    let savePosition: (IssueViewPosition) -> Void
    let onPullRequest: (PullRequestIdentity) -> Void

    @State private var position = ScrollPosition()
    @State private var offset = 0.0
    @State private var isGestureScrolling = false
    @State private var restoredOffset = false
    @State private var refreshPosition: IssueViewPosition?
    @State private var credentialChecked = false
    @State private var load: Load?

    private struct Load: Equatable {
        var fresh = false
        var comments = false
        var intent = ForgeIntent.explicit
        let id = UUID()
    }

    private struct LoadContext: Equatable {
        let load: Load?
        let connection: Connection
    }

    private struct Connection: Equatable {
        let profile: SourceControlProfile?
        let visible: Bool
        let openedByUser: Bool
        var mayLoad: Bool { openedByUser || profile?.automatic == true }
        var intent: ForgeIntent { !openedByUser && profile?.automatic == true ? .automatic : .explicit }
    }

    private var profile: SourceControlProfile? { IssueDocumentOpener.profile(for: model.identity) }

    var body: some View {
        @Bindable var model = model
        let connection = Connection(profile: profile, visible: isVisible, openedByUser: openedByUser)
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if profile == nil {
                        Text(
                            String(
                                localized: "Set up Source Control for \(model.identity.host), then reopen this issue.",
                                comment: "Issue unavailable without its saved account")
                        )
                        .awFont(AwFont.UI.body)
                        Button(String(localized: "Open Settings", comment: "Open Source Control settings")) { openSettings() }
                            .awButtonStyle(.primary)
                    } else if !connection.mayLoad, load == nil, model.entry == nil, model.destination == nil, model.problem == nil {
                        Button(String(localized: "Load Issue", comment: "Load a restored GitHub issue")) { load = Load() }
                            .awButtonStyle(.primary)
                    } else if credentialChecked || model.problem != nil {
                        if let problem = model.problem {
                            ForgeReadStatusBanner(title: title(for: problem), detail: detail(for: problem), lastUpdated: model.loadedAt)
                            if needsSettings(problem) {
                                Button(String(localized: "Open Settings", comment: "Open Source Control settings")) { openSettings() }
                                    .awButtonStyle(.primary)
                            }
                            Button(String(localized: "Try Again", comment: "Retry reading an issue with the same account")) {
                                load = Load(fresh: true)
                            }
                            .awButtonStyle(.link)
                            .disabled(model.request != nil)
                        }
                        if let destination = model.destination {
                            Text(String(localized: "This issue moved.", comment: "An issue was transferred to another repository"))
                                .awFont(AwFont.UI.sectionHead)
                            Button(String(localized: "Open Destination", comment: "Open a transferred issue in the browser")) {
                                GhosttyRuntime.openURL(destination)
                            }
                            .awButtonStyle(.link)
                        } else if let entry = model.entry {
                            issue(entry)
                            Divider()
                            DisclosureGroup(isExpanded: $model.discussionExpanded) {
                                discussion(entry)
                            } label: {
                                ForgeDiscussionHeading(count: entry.comments)
                                    .accessibilityLabel(LocalizedPluralStrings.issueComments(count: entry.comments))
                            }
                        } else if model.problem == nil {
                            loading
                        }
                    } else {
                        loading
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(AwSpacing.panelPadding)
            }
            .accessibilityLabel(model.identity.tabTitle)
            .focusable()
            .focused(readerFocus)
            .scrollPosition($position)
            .onScrollGeometryChange(for: Double.self) { geometry in
                max(0, Double(geometry.contentOffset.y + geometry.contentInsets.top))
            } action: { old, new in
                offset = new
                // Scrollbar and keyboard scrolling have no gesture phase to save after.
                if !isGestureScrolling, Int(old / 24) != Int(new / 24) { persistPosition() }
            }
            .onScrollPhaseChange { _, phase in
                isGestureScrolling = phase != .idle
                if phase == .idle { persistPosition() }
            }
            .onChange(of: credentialChecked) { _, checked in
                if checked { restorePosition() }
            }
            .onChange(of: model.loadedAt) { _, _ in restorePosition() }
            .onChange(of: model.page) { _, _ in
                restorePosition()
                persistPosition()
            }
        }
        .background(Color.aw.surface.chrome)
        .focusSection()
        .task(id: connection) {
            guard let profile = connection.profile else {
                credentialChecked = false
                model.revoke()
                return
            }
            // Keep checked content mounted here. Removing it would reset the scroll position when the app reactivates.
            guard connection.visible else {
                persistPosition()
                return
            }
            if let credential = model.credential {
                let current = await ForgeClient.shared.currentCredentialGeneration(for: profile)
                guard !Task.isCancelled, self.profile == profile else { return }
                if current != credential { model.revoke() }
            }
            if model.entry != nil || model.destination != nil || model.problem != nil {
                credentialChecked = true
                restorePosition()
                // Closing the view cancels its paging, so continue a discussion that was still loading.
                if load == nil, model.discussionExpanded, let entry = model.entry, entry.comments > 0,
                    model.discussionProblem == nil, model.moreComments, model.page < max(1, restorePage)
                {
                    load = Load(comments: true, intent: connection.intent)
                }
            } else if connection.mayLoad {
                load = Load(intent: connection.intent)
            }
        }
        .task(id: LoadContext(load: load, connection: connection)) {
            guard let load, connection.visible, let profile = connection.profile else { return }
            await fetch(load, profile: profile)
        }
        .onChange(of: model.discussionExpanded) { _, expanded in
            if expanded, (model.entry?.comments ?? 0) > 0, model.page == 0, model.request == nil {
                load = Load(comments: true)
            }
            if !expanded { restorePosition() }
            persistPosition()
        }
        .onDisappear { persistPosition() }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                heading
                Spacer(minLength: 8)
                actions
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 8) {
                heading
                actions
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(AwSpacing.panelPadding)
    }

    private var heading: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(model.identity.repository)
                .awFont(AwFont.Mono.pill)
                .foregroundStyle(Color.aw.railText)
            Text(model.identity.tabTitle)
                .awFont(AwFont.UI.label)
                .foregroundStyle(Color.aw.text)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var actions: some View {
        HStack {
            Button {
                load = Load(fresh: true)
            } label: {
                Label(String(localized: "Refresh", comment: "Refresh issue content"), systemImage: "arrow.clockwise")
            }
            .disabled(profile == nil || model.request != nil)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(model.identity.webURL.absoluteString, forType: .string)
            } label: {
                Label(String(localized: "Copy Link", comment: "Copy the issue URL"), systemImage: "link")
            }
            Button {
                GhosttyRuntime.openURL(model.identity.webURL)
            } label: {
                Label(String(localized: "Open on GitHub", comment: "Open the issue in the browser"), systemImage: "arrow.up.right")
            }
        }
        .labelStyle(.iconOnly)
        .awButtonStyle(.ghost)
    }
}

extension IssuePaneView {
    private func issue(_ entry: IssueReader.Entry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            AgentActionFlowLayout(spacing: 6) {
                let closed = entry.state == "closed"
                AwPill(
                    closed
                        ? String(localized: "Closed", comment: "GitHub issue state")
                        : String(localized: "Open", comment: "GitHub issue state"),
                    state: closed ? .idle : .output,
                    baseSurface: Color.aw.surface.chrome
                )
                ForEach(entry.labels.indices, id: \.self) { index in
                    AwPill(entry.labels[index].name)
                }
            }
            Text(entry.title)
                .awFont(AwFont.UI.sectionHead)
                .accessibilityAddTraits(.isHeader)
                .textSelection(.enabled)
            author(entry.user, at: entry.createdAt)
            markdown(entry.body, limit: IssueReader.maximumBodyLength)
        }
    }

    private func discussion(_ entry: IssueReader.Entry) -> some View {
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
                Text(String(localized: "No comments", comment: "An issue has no comments")).awFont(AwFont.UI.body)
            } else if model.page == IssueReader.maximumPages, model.comments.count < entry.comments {
                shortened
            }
        }
        .padding(.top, 10)
    }

    private var loading: some View {
        ProgressView().controlSize(.small)
            .accessibilityLabel(String(localized: "Loading issue", comment: "GitHub issue loading indicator"))
    }

    private var shortened: some View {
        Text(String(localized: "Content shortened. Open on GitHub to read the rest.", comment: "Issue exceeded a display limit"))
            .awFont(AwFont.UI.meta)
            .foregroundStyle(Color.aw.railText)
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
        .awFont(AwFont.UI.meta)
        .foregroundStyle(Color.aw.railText)
        .accessibilityElement(children: .combine)
    }

    private var restoreTarget: IssueViewPosition { refreshPosition ?? savedPosition }

    private var restorePage: Int {
        min(restoreTarget.discussionPage ?? 0, IssueReader.maximumPages)
    }

    private func restorePosition() {
        guard credentialChecked, let entry = model.entry, !restoredOffset else { return }
        if model.discussionExpanded, entry.comments > 0, model.moreComments, model.page < restorePage { return }
        restoredOffset = true
        if restoreTarget.offset > 0 {
            offset = restoreTarget.offset
            position.scrollTo(y: restoreTarget.offset)
        }
    }

    private func persistPosition() {
        if restoredOffset, credentialChecked, model.entry != nil {
            savePosition(IssueViewPosition(offset: offset, discussionPage: model.discussionExpanded ? model.page : nil))
        }
    }

    private func openSettings() {
        NotificationCenter.default.post(name: .openSourceControlSettings, object: model.identity.host)
    }

    private func fetch(_ load: Load, profile: SourceControlProfile) async {
        model.request = load.id
        defer {
            if model.request == load.id { model.request = nil }
            if self.load == load, !Task.isCancelled { self.load = nil }
        }
        let reader = IssueReader(identity: model.identity, profile: profile)
        do {
            if load.comments {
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
            } else {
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

    private func needsSettings(_ problem: ForgeError) -> Bool {
        switch problem {
        case .authenticationRequired, .accountMismatch, .profileChanged: true
        default: false
        }
    }

    private func title(for problem: ForgeError) -> String {
        switch problem {
        case .offline, .paused(.offline, _): String(localized: "Offline", comment: "GitHub connection is offline")
        case .paused(.providerThrottle, _), .providerStatus(429):
            String(localized: "GitHub asked us to wait", comment: "GitHub rate-limited an issue request")
        case .paused: String(localized: "Updates paused", comment: "GitHub request budget paused")
        default: String(localized: "Issue unavailable", comment: "Issue could not be loaded")
        }
    }

    private func detail(for problem: ForgeError) -> String {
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
