import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

@MainActor
enum PullRequestPaneReviewedRevisions {
    struct Entry {
        let identity: PullRequestIdentity
        let repositoryID: String
        let pullRequestID: String
        let revision: PublishedChangesRevision

        func matches(_ target: PullRequestWriteTarget) -> Bool {
            identity == target.identity && repositoryID == target.repositoryID && pullRequestID == target.pullRequestID
        }
    }

    // A tab may be unmounted during a workspace or document switch.
    static var byDocument: [DocumentPane.ID: Entry] = [:]
}

struct PullRequestPaneView: View {
    let document: DocumentPane
    let isVisible: Bool
    let refreshRequest: UUID?
    let onViewStateChange: (PullRequestViewState) -> Void
    let openSourceControlSettings: () -> Void
    var onRefreshRequestConsumed: (UUID) -> Void = { _ in }
    var onFocusableView: ((NSView) -> Void)?
    var onDocumentUnavailable: (() -> Void)?
    var terminalSessionID: TerminalSession.ID?
    var localWorkspace: TerminalSession?
    var initialScroll: DocumentTabMemory.PullRequestScroll?
    var onRegisterScrollCapture: ((@escaping @MainActor () -> DocumentTabMemory.PullRequestScroll) -> Void)?

    final class ScrollOffsets {
        var reader: CGFloat?
        var changes: PublishedChangesView.Viewport?
    }

    @Environment(\.openURL) var openURL
    @AccessibilityFocusState private var pullRequestFocused: Bool
    @AccessibilityFocusState var reviewFocused: Bool
    @FocusState var reviewKeyFocused: Bool
    @Environment(\.awTextScale) private var textScale
    @State var feed: PullRequestFeed?
    @State var documentSearch = DocumentSearch()
    @State var viewer = UUID()
    @State private var startedRefreshRequest: UUID?
    @State private var refreshBaseline: UUID?
    @State private var reviewedRevision: PullRequestPaneReviewedRevisions.Entry?
    @State private var activeMerge: PullRequestWriteTarget?
    @State var mergePresentations = PullRequestMergePresentations.shared
    @State var activeReview: PullRequestWriteTarget?
    @State private var pendingReviewRefresh: PullRequestReviewDraftStore.Key?
    @State private var initialReviewLine: UUID?
    @State private var publishedReviewSnapshot: PublishedChangesSnapshot?
    @State var reviewDrafts = PullRequestReviewDraftStore.shared
    @State private var reviewJump: PublishedChangesView.ReviewJump?
    @State private var changesActivation: PublishedChangesView.Activation?
    final class FocusTargets {
        weak var reader: NSView?
        weak var changes: NSView?
    }

    @State var focusTargets = FocusTargets()
    @State var scope: PullRequestViewState.View = .pullRequest
    @FocusState private var changesFocused: Bool
    @State var anchor: String?
    @State var pendingReaderRestore: String?
    @State var descriptionRendered = false
    @State var checksAtTop = false
    @State var discussionAtTop = false
    @State var tracksReaderSection = false
    @State var firstVisibleReaderSection: String?
    @State var checksExpanded = false
    @State var discussionExpanded = false
    @State var restoredNavigation = false
    @State var readerPosition = ScrollPosition()
    @State var readerHasViewport = false
    @State var restoredReaderOffset = false
    @State var liveScroll = ScrollOffsets()

    var identity: PullRequestIdentity? { document.pullRequestIdentity }

    private var profile: SourceControlProfile? {
        guard let identity else { return nil }
        return SourceControlProfiles.shared.profiles.first {
            $0.id == identity.profileID && $0.host == identity.host
                && $0.expectedAccount?.id == identity.accountID
                && $0.expectedAccount?.login.caseInsensitiveCompare(identity.accountLogin) == .orderedSame
        }
    }

    var currentFeed: PullRequestFeed? {
        guard let feed, feed.repository.profile == profile, feed.number == identity?.number,
            feed.repository.slug == identity?.repository
        else { return nil }
        return feed
    }

    var conversation: PullRequestConversationContext? {
        guard let identity, let feed = currentFeed else { return nil }
        return PullRequestConversationContext(pullRequest: identity, feed: feed)
    }

    var mergeStatus: String {
        guard let feed = currentFeed, feed.problem == nil, let summary = feed.summary else {
            return String(localized: "Merge status unavailable")
        }
        switch summary.state {
        case .merged: return String(localized: "Merged")
        case .closed: return String(localized: "Closed")
        case .open: break
        }
        if let identity, let outcome = mergePresentations.outcomes[identity] {
            return PullRequestMergeConfirmationView.status(outcome)
        }
        switch summary.mergeState {
        case "CLEAN": return String(localized: "GitHub · Mergeable")
        case "BLOCKED": return String(localized: "Merge blocked")
        case "BEHIND": return String(localized: "GitHub · Branch behind")
        case "DIRTY": return String(localized: "GitHub · Conflicts")
        case "DRAFT": return String(localized: "Draft")
        case "UNSTABLE", "HAS_HOOKS": return String(localized: "GitHub · Rules apply")
        default: return String(localized: "Merge status unavailable")
        }
    }

    var mergeObservations: String {
        guard let feed = currentFeed, feed.problem == nil, let summary = feed.summary else { return "" }
        return PullRequestMergeConfirmationView.observationLabels(
            checks: summary.checkStatus, review: summary.reviewDecision
        )
    }

    func openMergeStatus(_ target: PullRequestWriteTarget) {
        guard activeReview == nil, activeMerge == nil else { return }
        dismissFind()
        onDocumentUnavailable?()
        activeMerge = target
    }

    var verifiedWriteTarget: PullRequestWriteTarget? {
        guard let identity, let feed = currentFeed, let generation = feed.verifiedCredentialGeneration,
            let summary = feed.summary
        else { return nil }
        return try? PullRequestWriteTarget(identity: identity, summary: summary, credentialGeneration: generation)
    }

    private var reviewTarget: PullRequestWriteTarget? {
        guard let target = verifiedWriteTarget, target.state == .open else { return nil }
        return target
    }

    var acceptedPublishedRevision: PublishedChangesRevision? {
        guard let target = verifiedWriteTarget else { return nil }
        return (reviewedRevision ?? PullRequestPaneReviewedRevisions.byDocument[document.id])
            .flatMap { $0.matches(target) ? $0.revision : nil }
    }

    var hasReviewedLatest: Bool {
        guard currentFeed?.problem == nil, let target = verifiedWriteTarget, let acceptedPublishedRevision,
            let revision = PublishedChangesRevision(base: target.baseOID, head: target.headOID)
        else { return false }
        return acceptedPublishedRevision.matches(revision)
    }

    private func initializeReviewedRevision() {
        guard isVisible, currentFeed?.problem == nil, let target = verifiedWriteTarget else { return }
        if let entry = PullRequestPaneReviewedRevisions.byDocument[document.id], entry.matches(target) {
            if reviewedRevision?.matches(target) != true { reviewedRevision = entry }
        } else if let revision = PublishedChangesRevision(base: target.baseOID, head: target.headOID) {
            saveReviewedRevision(revision, for: target)
        }
    }

    private func saveReviewedRevision(_ revision: PublishedChangesRevision, for target: PullRequestWriteTarget) {
        let entry = PullRequestPaneReviewedRevisions.Entry(
            identity: target.identity, repositoryID: target.repositoryID, pullRequestID: target.pullRequestID,
            revision: revision
        )
        PullRequestPaneReviewedRevisions.byDocument[document.id] = entry
        reviewedRevision = entry
    }

    private func acceptPublishedRevision(_ snapshot: PublishedChangesSnapshot) {
        guard isVisible, scope == .changes, currentFeed?.problem == nil,
            let target = verifiedWriteTarget, snapshot.comparison == .entire, snapshot.fallback == nil,
            snapshot.revision.head == target.headOID.lowercased(), snapshot.revision.base == target.baseOID.lowercased(),
            snapshot.credentialGeneration == target.credentialGeneration
        else { return }
        saveReviewedRevision(snapshot.revision, for: target)
    }

    func isCurrentReview(_ target: PullRequestWriteTarget) -> Bool {
        guard let current = reviewTarget, currentFeed?.problem == nil, hasReviewedLatest else { return false }
        return PullRequestReviewDraftStore.Key(current) == PullRequestReviewDraftStore.Key(target)
    }

    private var isPullRequestAuthor: Bool {
        guard let author = currentFeed?.summary?.author, let identity else { return true }
        return author.caseInsensitiveCompare(identity.accountLogin) == .orderedSame
    }

    @ViewBuilder
    private var activeReviewComposer: some View {
        if let activeReview, let current = verifiedWriteTarget,
            PullRequestReviewDraftStore.Key(activeReview).matchesVerifiedIdentity(.init(current))
        {
            PullRequestReviewComposer(
                target: activeReview, title: currentFeed?.summary?.title, snapshot: publishedReviewSnapshot,
                isCurrent: isCurrentReview(activeReview), isAuthor: isPullRequestAuthor,
                onSuccess: { pendingReviewRefresh = .init(current) },
                onClose: {
                    if self.activeReview.map(PullRequestReviewDraftStore.Key.init)
                        == PullRequestReviewDraftStore.Key(activeReview)
                    {
                        closeReview()
                    }
                },
                reconciliationTarget: currentFeed?.problem == nil ? current : nil, initialLine: initialReviewLine
            )
            .id(PullRequestReviewDraftStore.Key(activeReview))
        } else if activeReview != nil {
            VStack(alignment: .leading, spacing: 14) {
                Text("Review unavailable").dialogTitle()
                Text("Verify the source control connection to resume this review.")
                Button("Close", action: closeReview)
                    .awButtonStyle(.ghost)
                    .keyboardShortcut(.cancelAction)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .dialogSurface()
        }
    }

    private var reviewPresented: Binding<Bool> {
        Binding(
            get: { activeReview != nil },
            set: { if !$0 { closeReview() } }
        )
    }

    private func closeReview() {
        guard let activeReview else { return }
        let key = PullRequestReviewDraftStore.Key(activeReview)
        reviewDrafts.markStale(key)
        if !reviewDrafts[key].hasContent { reviewDrafts.discard(key) }
        self.activeReview = nil
    }

    func openReview(_ target: PullRequestWriteTarget, line: UUID? = nil) {
        initialReviewLine = line
        reviewDrafts.register(target)
        if !isCurrentReview(target) { reviewDrafts.markStale(.init(target)) }
        activeReview = target
    }

    private func beginLineReview(head: String, location: UnifiedPatch.Location) {
        guard let target = reviewTarget, isCurrentReview(target), let snapshot = publishedReviewSnapshot,
            snapshot.revision.head == head, snapshot.revision.base == target.baseOID.lowercased(),
            snapshot.revision.head == target.headOID.lowercased(), snapshot.comparison == .entire,
            !snapshot.patch.isTruncated,
            snapshot.credentialGeneration == target.credentialGeneration,
            snapshot.patch.files.contains(where: { $0.row(at: location) != nil })
        else { return }
        let key = PullRequestReviewDraftStore.Key(target)
        guard !reviewDrafts.blocksSubmission(for: key) else { return }
        if !reviewDrafts[key].lines.contains(where: { $0.location == location }), reviewDrafts[key].lines.count < 20 {
            reviewDrafts[key].confirmation = nil
            reviewDrafts[key].lines.append(.init(location: location))
        }
        openReview(target, line: reviewDrafts[key].lines.first { $0.location == location }?.id)
    }

    private func selectPublishedReviewSnapshot(_ snapshot: PublishedChangesSnapshot) {
        guard let target = reviewTarget, snapshot.comparison == .entire,
            !snapshot.patch.isTruncated,
            snapshot.revision.head == target.headOID.lowercased(),
            snapshot.revision.base == target.baseOID.lowercased(),
            snapshot.credentialGeneration == target.credentialGeneration
        else { return }
        publishedReviewSnapshot = snapshot
    }

    var isEditingDescription: Bool {
        guard let conversation, let key = descriptionDraftKey else { return false }
        return conversation.drafts[key] != nil
    }
}

extension PullRequestPaneView {

    var body: some View {
        VStack(spacing: 0) {
            titleBar.disabled(activeMerge != nil)
            rule
            if activeMerge == nil && scope == .pullRequest && !isEditingDescription {
                DocumentFindBar(search: documentSearch, isTranscript: false)
            }
            if activeMerge == nil, let conversation, let key = conversation.uncertainKey,
                !requiresSettings(currentFeed?.problem)
            {
                PullRequestConversationFeedback(context: conversation, key: key)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(AwSpacing.panelPadding)
                rule
            }
            ZStack {
                content
                    .opacity(activeMerge == nil ? 1 : 0)
                    .disabled(activeMerge != nil)
                    .allowsHitTesting(activeMerge == nil)
                    .accessibilityHidden(activeMerge != nil)
                if let activeMerge {
                    PullRequestMergeConfirmationView(
                        target: activeMerge, currentTarget: verifiedWriteTarget,
                        unavailableConnection: currentFeed?.problem != nil,
                        inspectedRevision: hasReviewedLatest,
                        onReviewChanges: {
                            self.activeMerge = nil
                            show(.changes)
                        },
                        onProviderUpdate: {
                            if verifiedWriteTarget?.profile == activeMerge.profile,
                                verifiedWriteTarget?.credentialGeneration == activeMerge.credentialGeneration
                            {
                                currentFeed?.refresh()
                            }
                        },
                        dismiss: { self.activeMerge = nil }
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            rule
            if activeMerge == nil {
                footer
            }
        }
        .foregroundStyle(Color.aw.text)
        .background(Color.aw.surface.window)
        .sheet(
            isPresented: reviewPresented,
            onDismiss: {
                reviewFocused = true
                reviewKeyFocused = true
            }, content: { activeReviewComposer }
        )
        .onAppear {
            onRegisterScrollCapture? {
                let offset = restoredReaderOffset ? liveScroll.reader : initialScroll?.reader?.offset ?? liveScroll.reader
                return DocumentTabMemory.PullRequestScroll(
                    reader: offset.map {
                        .init(offset: $0, checksExpanded: checksExpanded, discussionExpanded: discussionExpanded)
                    },
                    changes: liveScroll.changes ?? initialScroll?.changes
                )
            }
            updateConnection()
        }
        .onChange(of: profile) { updateConnection() }
        .onChange(of: pendingReviewRefresh) { refreshAfterReviewIfVisible() }
        .onChange(of: isVisible) {
            if !isVisible { pendingReaderRestore = nil }
            updateConnection()
            initializeReviewedRevision()
        }
        .onChange(of: verifiedWriteTarget.map(PullRequestReviewDraftStore.Key.init), initial: true) {
            initializeReviewedRevision()
        }
        .onChange(of: currentFeed?.problem == nil) { initializeReviewedRevision() }
        .onChange(of: refreshRequest) { updateConnection() }
        .onChange(of: currentFeed?.explicitRefreshCompletion) {
            guard let current = currentFeed?.explicitRefreshCompletion, let request = startedRefreshRequest,
                current != refreshBaseline
            else { return }
            onRefreshRequestConsumed(request)
            refreshBaseline = current
        }
        .onChange(of: isEditingDescription) { _, editing in
            if editing {
                dismissFind()
                onDocumentUnavailable?()
            }
        }
        .onChange(of: requiresSettings(currentFeed?.problem)) { _, unavailable in
            if unavailable {
                dismissFind()
                onDocumentUnavailable?()
            }
        }
        .onDisappear {
            if let activeReview { reviewDrafts.markStale(.init(activeReview)) }
            feed?.setVisible(false, for: viewer)
            setTerminalActivityFeed(nil)
        }
    }

    private func titleBarBranch(_ branch: String) -> some View {
        Text(branch)
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(Color.aw.railText)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(branch)
    }

    private var titleBar: some View {
        HStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { scopeButtons }.fixedSize(horizontal: true, vertical: false)
                AgentActionFlowLayout(spacing: 4) { scopeButtons }
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            if let branch = currentFeed?.summary?.headRef {
                ViewThatFits(in: .horizontal) {
                    titleBarBranch(branch)
                        .fixedSize(horizontal: true, vertical: false)
                    titleBarBranch(branch)
                        .frame(idealWidth: 68 * textScale)
                    Color.clear
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
            }
            if let feed = currentFeed, !requiresSettings(feed.problem) {
                Button {
                    feed.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .awButtonStyle(.link)
                .accessibilityLabel("Refresh pull request")
                .help("Refresh pull request")
                .disabled(feed.isRefreshing)
            }
            if let identity {
                Button {
                    openURL(identity.webURL)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                }
                .awButtonStyle(.link)
                .accessibilityLabel("Open pull request in browser")
                .help("Open in Browser")
            }
        }
        .padding(.horizontal, 9)
        .frame(minHeight: AwSpacing.titlebar)
        .background(Color.aw.surface.chrome)
    }

    var readerLabel: String { identity?.tabTitle ?? String(localized: "Overview") }

    @ViewBuilder
    private var scopeButtons: some View {
        Button("Overview") { show(.pullRequest) }
            .accessibilityLabel(Text(readerLabel))
            .accessibilityHint("Show the pull request overview")
            .accessibilityInputLabels([Text("Overview"), Text(readerLabel)])
            .awButtonStyle(scope == .pullRequest ? .primary : .link)
            .accessibilityFocused($pullRequestFocused)
            .accessibilityAddTraits(scope == .pullRequest ? .isSelected : [])

        Button("Changes") { show(.changes) }
            .awButtonStyle(scope == .changes ? .primary : .link)
            .focused($changesFocused)
            .accessibilityAddTraits(scope == .changes ? .isSelected : [])
    }

    @ViewBuilder
    private var content: some View {
        if let feed = currentFeed, let identity, let summary = feed.summary, !requiresSettings(feed.problem) {
            ZStack {
                // Keep the rendered description, scroll offset and open composers across tab switches.
                reader(feed, summary)
                    .opacity(scope == .pullRequest ? 1 : 0)
                    .disabled(scope != .pullRequest)
                    .allowsHitTesting(scope == .pullRequest)
                    .accessibilityHidden(scope != .pullRequest)
                PublishedChangesView(
                    identity: identity, feed: feed, localWorkspace: localWorkspace,
                    isVisible: isVisible && scope == .changes, reviewJump: reviewJump,
                    onReviewLine: beginLineReview,
                    onReviewSnapshot: selectPublishedReviewSnapshot,
                    onFocusableView: {
                        focusTargets.changes = $0
                        if scope == .changes { onFocusableView?($0) }
                    },
                    activation: changesActivation,
                    onActivationConsumed: { activation in
                        if changesActivation == activation { changesActivation = nil }
                    },
                    reviewedRevision: acceptedPublishedRevision,
                    initialViewport: initialScroll?.changes,
                    onViewportChanged: { liveScroll.changes = $0 },
                    onLoadLatestRevision: acceptPublishedRevision
                )
                .opacity(scope == .changes ? 1 : 0)
                .allowsHitTesting(scope == .changes)
                .accessibilityHidden(scope != .changes)
            }
            .onChange(of: scope) {
                if let target = scope == .changes ? focusTargets.changes : focusTargets.reader {
                    onFocusableView?(target)
                }
            }
        } else if currentFeed == nil || requiresSettings(currentFeed?.problem) {
            connectionProblem(currentFeed?.problem)
        } else if let problem = currentFeed?.problem {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(problemTitle(problem)).awFont(AwFont.UI.sectionHead)
                    Text(problemDetail(problem)).awFont(AwFont.UI.body)
                    Button("Refresh") { currentFeed?.refresh() }.awButtonStyle(.primary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(AwSpacing.panelPadding)
            }
        } else if currentFeed?.isRefreshing == true || (currentFeed?.lastUpdated == nil && refreshRequest != nil) {
            ProgressView("Loading pull request")
                .awFont(AwFont.UI.body)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Button("Load Pull Request") { currentFeed?.refresh() }
                .awButtonStyle(.primary)
                .padding(AwSpacing.panelPadding)
        }
    }
}

extension PullRequestPaneView {

    func show(_ view: PullRequestViewState.View, jump: PublishedChangesView.ReviewJump? = nil) {
        reviewJump = jump
        changesActivation = nil
        if view == .changes {
            // A banner can disappear behind Changes. Preserve an aligned heading, never snap back from a reply.
            if scope == .pullRequest, !tracksReaderSection, pendingReaderRestore == nil {
                if checksAtTop { pendingReaderRestore = "checks" }
                if discussionAtTop { pendingReaderRestore = "conversation" }
            }
            changesFocused = true
            dismissFind()
            if let feed = currentFeed, let summary = feed.summary, let credential = feed.verifiedCredentialGeneration {
                changesActivation = .init(providerID: summary.id, credential: credential)
            }
        }
        scope = view
        currentFeed?.noteActivity()
        updateDetailDemand()
        publishNavigation()
    }

    func publishNavigation() {
        guard restoredNavigation else { return }
        let section: PullRequestViewState.Section
        if anchor == "checks" {
            section = .checks
        } else if anchor == "conversation" || anchor?.hasPrefix("discussion-") == true {
            section = .conversation
        } else {
            section = .description
        }
        onViewStateChange(PullRequestViewState(view: scope, section: section, anchor: anchor))
    }

    private func refreshAfterReviewIfVisible() {
        guard let pendingReviewRefresh, let currentFeed, currentFeed.hasVisibleViewers else { return }
        self.pendingReviewRefresh = nil
        guard let latest = verifiedWriteTarget, pendingReviewRefresh.matchesVerifiedIdentity(.init(latest)) else { return }
        currentFeed.refresh()
    }

    private func updateConnection() {
        if !restoredNavigation {
            let saved = document.pullRequestViewState
            scope = saved?.view ?? .pullRequest
            checksExpanded = initialScroll?.reader?.checksExpanded ?? (saved?.section == .checks)
            discussionExpanded = initialScroll?.reader?.discussionExpanded ?? (saved?.section == .conversation)
            switch saved?.section {
            case .checks: anchor = saved?.anchor ?? "checks"
            case .conversation: anchor = saved?.anchor ?? "conversation"
            default: anchor = saved?.anchor ?? "description"
            }
            restoredNavigation = true
        }
        guard let profile, let identity else {
            feed?.setVisible(false, for: viewer)
            feed = nil
            setTerminalActivityFeed(nil)
            onDocumentUnavailable?()
            if isVisible, let refreshRequest {
                onRefreshRequestConsumed(refreshRequest)
            }
            return
        }
        if currentFeed == nil {
            feed?.setVisible(false, for: viewer)
            feed = PullRequestFeed.acquire(ForgeRepository(profile: profile, slug: identity.repository), number: identity.number)
            startedRefreshRequest = nil
        }
        feed?.setVisible(isVisible, for: viewer)
        refreshAfterReviewIfVisible()
        setTerminalActivityFeed(isVisible ? feed : nil)
        updateDetailDemand()
        if isVisible, let refreshRequest, refreshRequest != startedRefreshRequest {
            pullRequestFocused = true
            startedRefreshRequest = refreshRequest
            refreshBaseline = feed?.explicitRefreshCompletion
            feed?.opened()
        } else if !isVisible {
            startedRefreshRequest = nil
            refreshBaseline = nil
        }
    }

    private func dismissFind() {
        documentSearch.fieldFocusChanged(false)
        documentSearch.state.hide()
    }

    private func setTerminalActivityFeed(_ feed: PullRequestFeed?) {
        guard let terminalSessionID else { return }
        PullRequestTerminalActivity.setFeed(feed, for: terminalSessionID, viewer: viewer)
    }

    private func openFiles() {
        if let identity { openURL(identity.webURL.appendingPathComponent("files")) }
    }

    func stateLabel(_ summary: PullRequestSummary) -> String {
        switch summary.state {
        case .open:
            if summary.isDraft { String(localized: "Draft") } else { String(localized: "Open") }
        case .closed: String(localized: "Closed")
        case .merged: String(localized: "Merged")
        }
    }

    func stateColor(_ summary: PullRequestSummary) -> Color {
        switch summary.state {
        case .open: summary.isDraft ? Color.aw.railText : Color.aw.status.output
        case .closed: Color.aw.status.needs
        case .merged: Color.aw.mauve
        }
    }
}
