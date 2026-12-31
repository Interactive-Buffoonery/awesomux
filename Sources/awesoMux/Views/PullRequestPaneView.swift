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

    private final class ScrollOffsets {
        var reader: CGFloat?
        var changes: PublishedChangesView.Viewport?
    }

    @Environment(\.openURL) private var openURL
    @AccessibilityFocusState private var pullRequestFocused: Bool
    @AccessibilityFocusState private var reviewFocused: Bool
    @FocusState private var reviewKeyFocused: Bool
    @Environment(\.awTextScale) private var textScale
    @State private var feed: PullRequestFeed?
    @State private var documentSearch = DocumentSearch()
    @State private var viewer = UUID()
    @State private var startedRefreshRequest: UUID?
    @State private var refreshBaseline: UUID?
    @State private var reviewedRevision: PullRequestPaneReviewedRevisions.Entry?
    @State private var activeMerge: PullRequestWriteTarget?
    @State private var mergePresentations = PullRequestMergePresentations.shared
    @State private var activeReview: PullRequestWriteTarget?
    @State private var pendingReviewRefresh: PullRequestReviewDraftStore.Key?
    @State private var initialReviewLine: UUID?
    @State private var publishedReviewSnapshot: PublishedChangesSnapshot?
    @State private var reviewDrafts = PullRequestReviewDraftStore.shared
    @State private var reviewJump: PublishedChangesView.ReviewJump?
    @State private var changesActivation: PublishedChangesView.Activation?
    private final class FocusTargets {
        weak var reader: NSView?
        weak var changes: NSView?
    }

    @State private var focusTargets = FocusTargets()
    @State private var scope: PullRequestViewState.View = .pullRequest
    @FocusState private var changesFocused: Bool
    @State private var anchor: String?
    @State private var pendingReaderRestore: String?
    @State private var descriptionRendered = false
    @State private var checksAtTop = false
    @State private var discussionAtTop = false
    @State private var tracksReaderSection = false
    @State private var firstVisibleReaderSection: String?
    @State private var checksExpanded = false
    @State private var discussionExpanded = false
    @State private var restoredNavigation = false
    @State private var readerPosition = ScrollPosition()
    @State private var readerHasViewport = false
    @State private var restoredReaderOffset = false
    @State private var liveScroll = ScrollOffsets()

    private var identity: PullRequestIdentity? { document.pullRequestIdentity }

    private var profile: SourceControlProfile? {
        guard let identity else { return nil }
        return SourceControlProfiles.shared.profiles.first {
            $0.id == identity.profileID && $0.host == identity.host
                && $0.expectedAccount?.id == identity.accountID
                && $0.expectedAccount?.login.caseInsensitiveCompare(identity.accountLogin) == .orderedSame
        }
    }

    private var currentFeed: PullRequestFeed? {
        guard let feed, feed.repository.profile == profile, feed.number == identity?.number,
            feed.repository.slug == identity?.repository
        else { return nil }
        return feed
    }

    private var conversation: PullRequestConversationContext? {
        guard let identity, let feed = currentFeed else { return nil }
        return PullRequestConversationContext(pullRequest: identity, feed: feed)
    }

    private var mergeStatus: String {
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

    private var mergeObservations: String {
        guard let feed = currentFeed, feed.problem == nil, let summary = feed.summary else { return "" }
        return PullRequestMergeConfirmationView.observationLabels(
            checks: summary.checkStatus, review: summary.reviewDecision
        )
    }

    private func openMergeStatus(_ target: PullRequestWriteTarget) {
        guard activeReview == nil, activeMerge == nil else { return }
        dismissFind()
        onDocumentUnavailable?()
        activeMerge = target
    }

    private var verifiedWriteTarget: PullRequestWriteTarget? {
        guard let identity, let feed = currentFeed, let generation = feed.verifiedCredentialGeneration,
            let summary = feed.summary
        else { return nil }
        return try? PullRequestWriteTarget(identity: identity, summary: summary, credentialGeneration: generation)
    }

    private var reviewTarget: PullRequestWriteTarget? {
        guard let target = verifiedWriteTarget, target.state == .open else { return nil }
        return target
    }

    private var acceptedPublishedRevision: PublishedChangesRevision? {
        guard let target = verifiedWriteTarget else { return nil }
        return (reviewedRevision ?? PullRequestPaneReviewedRevisions.byDocument[document.id])
            .flatMap { $0.matches(target) ? $0.revision : nil }
    }

    private var hasReviewedLatest: Bool {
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

    private func isCurrentReview(_ target: PullRequestWriteTarget) -> Bool {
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

    private func openReview(_ target: PullRequestWriteTarget, line: UUID? = nil) {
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

    private var isEditingDescription: Bool {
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
            }
        ) { activeReviewComposer }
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

    private var readerLabel: String { identity?.tabTitle ?? String(localized: "Overview") }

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

    private func reader(_ feed: PullRequestFeed, _ summary: PullRequestSummary) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                readerSections(feed, summary)
            }
            .accessibilityLabel(Text(readerLabel))
            .scrollPosition($readerPosition)
            .onAppear {
                if initialScroll?.reader != nil {
                    tracksReaderSection = restoredReaderOffset
                } else if let section = savedReaderSection {
                    pendingReaderRestore = section
                    proxy.scrollTo(section, anchor: .top)
                } else {
                    tracksReaderSection = true
                }
            }
            .onDisappear {
                descriptionRendered = false
                pendingReaderRestore = nil
                tracksReaderSection = false
                firstVisibleReaderSection = nil
            }
            .onChange(of: pendingReaderRestore.map { readerDetailReady($0, feed: feed) }) { _, ready in
                guard let section = pendingReaderRestore, ready == true else { return }
                pendingReaderRestore = nil
                proxy.scrollTo(section, anchor: .top)
            }
            .onChange(of: checksExpanded) { _, expanded in
                if !expanded, (pendingReaderRestore ?? savedReaderSection) == "checks" { resumeReaderSectionTracking() }
            }
            .onChange(of: discussionExpanded) { _, expanded in
                if !expanded, (pendingReaderRestore ?? savedReaderSection) == "conversation" { resumeReaderSectionTracking() }
            }
            .onScrollPhaseChange { _, phase in
                if phase == .tracking || phase == .interacting || phase == .decelerating {
                    restoredReaderOffset = true
                    resumeReaderSectionTracking()
                }
            }
            .onKeyPress(keys: [.upArrow, .downArrow, .pageUp, .pageDown, .home, .end, .space]) { _ in
                restoredReaderOffset = true
                resumeReaderSectionTracking()
                return .ignored
            }
            // A clamped restore can show the previous section until the details arrive.
            .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.001) { sections in
                firstVisibleReaderSection = ["description", "checks", "conversation"].first(where: sections.contains)
                if scope == .pullRequest, tracksReaderSection, let firstVisibleReaderSection { anchor = firstVisibleReaderSection }
            }
            .onChange(of: anchor) { publishNavigation() }
            .onChange(of: readerCanRestore(feed), initial: true) { _, ready in
                if ready { restoreReaderOffset() }
            }
            .onScrollGeometryChange(for: ScrollGeometry.self) {
                $0
            } action: { old, new in
                liveScroll.reader = max(0, new.contentOffset.y + new.contentInsets.top)
                readerHasViewport = new.containerSize.height > 0 && new.contentSize.height > 0
                if restoredReaderOffset {
                    if old.contentOffset.y != new.contentOffset.y { resumeReaderSectionTracking() }
                } else if readerCanRestore(feed) {
                    restoreReaderOffset()
                }
                guard scope == .pullRequest, old.contentOffset.y != new.contentOffset.y else { return }
                // Scrollbar and AppKit key events can move a settled viewport without a gesture phase.
                if pendingReaderRestore != nil, old.contentOffset.y > 0,
                    new.visibleRect.maxY < new.contentSize.height - 1,
                    old.contentSize == new.contentSize, old.containerSize == new.containerSize
                {
                    resumeReaderSectionTracking()
                }
                if Int(old.contentOffset.y / 24) != Int(new.contentOffset.y / 24) { feed.noteActivity() }
            }
        }
    }

    private func readerCanRestore(_ feed: PullRequestFeed) -> Bool {
        restoredNavigation && !feed.isRefreshing
            && (!checksExpanded || !feed.isLoadingChecks)
            && (!discussionExpanded || !feed.isLoadingDiscussion)
            && readerDetailReady(savedReaderSection ?? "description", feed: feed)
    }

    private func restoreReaderOffset() {
        guard !restoredReaderOffset, let offset = initialScroll?.reader?.offset, readerHasViewport
        else { return }
        restoredReaderOffset = true
        liveScroll.reader = offset
        readerPosition.scrollTo(y: offset)
        if offset == 0 { resumeReaderSectionTracking() }
    }

    private var savedReaderSection: String? {
        if anchor == "checks" { return "checks" }
        if anchor == "conversation" || anchor?.hasPrefix("discussion-") == true { return "conversation" }
        return nil
    }

    private func readerDetailReady(_ section: String, feed: PullRequestFeed) -> Bool {
        guard isVisible, scope == .pullRequest, descriptionRendered || isEditingDescription else { return false }
        if section == "conversation", checksExpanded, feed.isLoadingChecks { return false }
        switch section {
        case "checks" where checksExpanded && feed.checks.isEmpty && feed.hasMoreChecks && feed.checksProblem == nil:
            return false
        case "conversation"
        where discussionExpanded && feed.discussion == PullRequestDiscussion() && feed.hasMoreDiscussion && feed.discussionProblem == nil:
            return false
        default:
            return true
        }
    }

    private func resumeReaderSectionTracking() {
        guard scope == .pullRequest, !tracksReaderSection else { return }
        pendingReaderRestore = nil
        tracksReaderSection = true
        if let firstVisibleReaderSection { anchor = firstVisibleReaderSection }
    }

    private func readerSections(_ feed: PullRequestFeed, _ summary: PullRequestSummary) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let problem = feed.problem {
                statusBanner(problem, lastUpdated: feed.lastUpdated)
            }
            if let acceptedPublishedRevision,
                acceptedPublishedRevision.head != summary.headOID.lowercased()
                    || acceptedPublishedRevision.base != summary.baseOID.lowercased()
            {
                HStack {
                    Label("New push", systemImage: "arrow.up.circle")
                    Spacer()
                    Button("View Changes") { show(.changes) }.awButtonStyle(.link)
                }
                .awFont(AwFont.UI.label)
                .padding(.vertical, 6)
            }
            description(summary)
                .id("description")
            rule
            checksSection(feed, summary)
                .onGeometryChange(for: Bool.self) {
                    abs($0.frame(in: .scrollView).minY) < 1
                } action: {
                    checksAtTop = $0
                }
                .id("checks")
            rule
            discussionSection(feed)
                .onGeometryChange(for: Bool.self) {
                    abs($0.frame(in: .scrollView).minY) < 1
                } action: {
                    discussionAtTop = $0
                }
                .id("conversation")
        }
        .scrollTargetLayout()
        .padding(.horizontal, AwSpacing.panelPadding)
        .padding(.bottom, 14)
    }

    private func descriptionIdentity(_ summary: PullRequestSummary) -> some View {
        let repository = identity?.repository ?? ""
        let state = Label(stateLabel(summary), systemImage: "arrow.triangle.branch")
            .foregroundStyle(stateColor(summary))
            .fixedSize()
        let repo = Text(repository)
            .foregroundStyle(Color.aw.railText)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(repository)
        let number = Text("#\(String(summary.number))")
            .foregroundStyle(Color.aw.railText)
            .fixedSize()

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 7) {
                state
                repo
                number
            }
            .fixedSize(horizontal: true, vertical: false)

            VStack(alignment: .leading, spacing: 4) {
                state
                HStack(spacing: 7) {
                    repo
                    number
                }
            }
        }
        .awFont(AwFont.UI.label)
    }

    private func description(_ summary: PullRequestSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            descriptionIdentity(summary)

            Text(summary.title)
                .awFont(AwFont.UI.sectionHead)
                .accessibilityAddTraits(.isHeader)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if let author = summary.author {
                Text(author)
                    .awFont(AwFont.UI.meta)
                    .foregroundStyle(Color.aw.railText)
                    .textSelection(.enabled)
            }
            branchPair(summary)
            descriptionHeading(summary)
            if let conversation, let key = descriptionDraftKey, conversation.drafts[key] != nil {
                PullRequestConversationComposer(
                    context: conversation, key: key,
                    title: String(localized: "PR description Markdown"),
                    submitLabel: String(localized: "Save Changes"),
                    allowEmpty: true,
                    canPost: summary.viewerCanUpdate == true
                ) { .editDescription(original: $0.original, replacement: $0.text) }
            } else {
                let body =
                    summary.body?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? summary.body ?? ""
                    : String(localized: "No description")
                PullRequestDescriptionText(
                    source: body, trustedHost: identity?.host, search: documentSearch,
                    onTextViewAvailable: {
                        focusTargets.reader = $0
                        if scope == .pullRequest { onFocusableView?($0) }
                    },
                    isRendered: $descriptionRendered
                )
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 16)
    }

    private var descriptionDraftKey: PullRequestConversationDrafts.Key? {
        conversation?.key(.description)
    }

    private func descriptionHeading(_ summary: PullRequestSummary) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { descriptionHeadingControls(summary) }
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 6) { descriptionHeadingControls(summary) }
        }
    }

    @ViewBuilder
    private func descriptionHeadingControls(_ summary: PullRequestSummary) -> some View {
        Text(String(localized: "Description"))
            .awFont(AwFont.UI.label)
            .accessibilityAddTraits(.isHeader)
        if summary.viewerCanUpdate == true, let conversation, conversation.credentialGeneration != nil,
            let key = descriptionDraftKey, conversation.drafts[key] == nil
        {
            Button(String(localized: "Edit Description")) {
                let body = summary.body ?? ""
                conversation.open(key, original: body, text: body)
            }
            .awButtonStyle(.link, wraps: true)
        }
    }
}

extension PullRequestPaneView {

    private func branchPair(_ summary: PullRequestSummary) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                branchChip(summary.headRef)
                Image(systemName: "arrow.right")
                    .foregroundStyle(Color.aw.railText)
                    .accessibilityHidden(true)
                branchChip(summary.baseRef)
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: 5) {
                branchChip(summary.headRef)
                Label {
                    branchChip(summary.baseRef)
                } icon: {
                    Image(systemName: "arrow.turn.down.right")
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("From \(summary.headRef) into \(summary.baseRef)"))
    }

    private func branchChip(_ branch: String) -> some View {
        Text(branch)
            .awFont(AwFont.Mono.meta)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Color.aw.surface.chrome, in: RoundedRectangle(cornerRadius: AwRadius.chip))
            .help(branch)
    }

    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 9) {
                mergeStatusControl.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                mergeAction.fixedSize(horizontal: true, vertical: false)
                footerControls.fixedSize(horizontal: true, vertical: false)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 9) {
                    mergeStatusControl
                    mergeAction
                }
                HStack(spacing: 9) { footerControls }
            }
            .fixedSize(horizontal: true, vertical: false)

            VStack(alignment: .leading, spacing: 8) {
                mergeStatusControl
                AgentActionFlowLayout(spacing: 6) {
                    mergeAction
                    footerControls
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .frame(minHeight: AwSpacing.footerChrome)
        .background(Color.aw.surface.chrome)
    }

    @ViewBuilder
    private var mergeStatusControl: some View {
        if let target = verifiedWriteTarget, currentFeed?.problem == nil {
            Button {
                openMergeStatus(target)
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { statusLabels }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 2) { statusLabels }
                }
            }
            .multilineTextAlignment(.leading)
            .awButtonStyle(.link, wraps: true)
            .disabled(activeReview != nil)
        } else if identity != nil {
            Text(mergeStatus)
                .awFont(AwFont.UI.meta)
                .foregroundStyle(Color.aw.railText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var statusLabels: some View {
        if !mergeObservations.isEmpty {
            HStack(spacing: 4) {
                if currentFeed?.summary?.checkStatus == "SUCCESS" {
                    Image(systemName: "checkmark").foregroundStyle(Color.aw.green).accessibilityHidden(true)
                }
                Text(mergeObservations).foregroundStyle(Color.aw.text)
            }
            .awFont(AwFont.UI.label)
        }
        HStack(spacing: 4) {
            if currentFeed?.summary?.mergeState == "BLOCKED", currentFeed?.summary?.state == .open,
                let identity, mergePresentations.outcomes[identity] == nil
            {
                Image(systemName: "nosign").foregroundStyle(Color.aw.yellow).accessibilityHidden(true)
            }
            Text(mergeStatus).foregroundStyle(Color.aw.railText)
        }
        .awFont(AwFont.UI.label)
    }

    @ViewBuilder
    private var mergeAction: some View {
        if let target = verifiedWriteTarget, currentFeed?.problem == nil, target.state == .open,
            !mergePresentations.hasPending(for: target.identity)
        {
            Button(String(localized: "Merge…")) { openMergeStatus(target) }
                .awButtonStyle(.ghost)
                .disabled(activeReview != nil)
        }
    }

    @ViewBuilder
    private var footerControls: some View {
        Group {
            if let target = verifiedWriteTarget {
                let draft = reviewDrafts[.init(target)]
                if target.state == .open || draft.hasContent || draft.isUncertain {
                    Button(draft.hasContent ? String(localized: "Resume review") : String(localized: "Review")) { openReview(target) }
                        .focused($reviewKeyFocused)
                        .accessibilityFocused($reviewFocused)
                        .awButtonStyle(.primary)
                        .disabled(!isCurrentReview(target) && !draft.hasContent && !draft.isUncertain)
                        .help(
                            hasReviewedLatest
                                ? String(localized: "Review this published revision")
                                : String(localized: "Load the latest published changes before reviewing")
                        )
                }
                let earlier = reviewDrafts.earlierDrafts(than: target)
                if earlier.count == 1, let draft = earlier.first {
                    Button("Earlier Draft") { openReview(draft) }
                        .awButtonStyle(.link)
                } else if !earlier.isEmpty {
                    Menu("Earlier Drafts") {
                        ForEach(Array(earlier.enumerated()), id: \.offset) { _, draft in
                            let state = reviewDrafts[.init(draft)]
                            Button {
                                openReview(draft)
                            } label: {
                                if state.isUncertain {
                                    Text("Check status · \(String(draft.headOID.prefix(7)))")
                                } else {
                                    Text("Draft · \(String(draft.headOID.prefix(7)))")
                                }
                            }
                        }
                    }
                    .menuStyle(.borderlessButton)
                }
            }
        }
    }

    private var rule: some View { Rectangle().fill(Color.aw.border2).frame(height: 1).accessibilityHidden(true) }
}

extension PullRequestPaneView {

    private func show(_ view: PullRequestViewState.View, jump: PublishedChangesView.ReviewJump? = nil) {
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

    private func publishNavigation() {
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

    private func stateLabel(_ summary: PullRequestSummary) -> String {
        switch summary.state {
        case .open: summary.isDraft ? String(localized: "Draft") : String(localized: "Open")
        case .closed: String(localized: "Closed")
        case .merged: String(localized: "Merged")
        }
    }

    private func stateColor(_ summary: PullRequestSummary) -> Color {
        switch summary.state {
        case .open: summary.isDraft ? Color.aw.railText : Color.aw.status.output
        case .closed: Color.aw.status.needs
        case .merged: Color.aw.mauve
        }
    }
}

private extension PullRequestPaneView {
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
                        .awFont(AwFont.UI.meta)
                        .foregroundStyle(Color.aw.railText)
                }
                ForEach(feed.checks) { check in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(check.name).fixedSize(horizontal: false, vertical: true)
                            Text(checkLabel(check.conclusion ?? check.status))
                                .awFont(AwFont.UI.meta)
                                .foregroundStyle(Color.aw.railText)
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
                    Text("No checks reported").foregroundStyle(Color.aw.railText)
                }
            }
            .awFont(AwFont.UI.body)
            .padding(.top, 10)
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text("Checks").awFont(AwFont.UI.label)
                    Spacer(minLength: 8)
                    checkSummary(summary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Checks").awFont(AwFont.UI.label)
                    checkSummary(summary)
                }
            }
        }
        .padding(.vertical, 11)
        .onChange(of: checksExpanded) { _, expanded in
            updateDetailDemand()
            if expanded, feed.checks.isEmpty, feed.hasMoreChecks { feed.loadMoreChecks() }
        }
    }

    @ViewBuilder
    func checkSummary(_ summary: PullRequestSummary) -> some View {
        let oid = summary.headOID
        if let status = summary.checkStatus {
            Text("\(checkLabel(status)) on \(String(oid.prefix(8)))")
                .awFont(AwFont.UI.meta)
                .foregroundStyle(Color.aw.railText)
                .fixedSize()
        } else {
            Text(String(oid.prefix(8)))
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.aw.railText)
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
                        .awFont(AwFont.UI.meta)
                        .foregroundStyle(Color.aw.railText)
                }
                if !feed.discussion.reviewThreadsAvailable {
                    Text("Open the pull request in your browser to see review threads.")
                        .awFont(AwFont.UI.meta)
                        .foregroundStyle(Color.aw.railText)
                }
                let comments = feed.discussion.comments + feed.discussion.reviews.map(\.comment)
                ForEach(comments.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }) { entry in
                    commentCard(entry, canQuote: feed.discussion.comments.contains { $0.id == entry.id })
                }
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
                if feed.isLoadingDiscussion {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading discussion")
                } else if feed.discussionProblem != nil {
                    Button("Retry discussion") { feed.reloadDiscussion() }.awButtonStyle(.link, wraps: true)
                } else if feed.hasMoreDiscussion {
                    let loaded = !comments.isEmpty || !feed.discussion.threads.isEmpty
                    Button(loaded ? "Load more discussion" : "Load discussion") { feed.loadMoreDiscussion() }
                        .awButtonStyle(.link, wraps: true)
                } else if comments.isEmpty, feed.discussion.threads.isEmpty {
                    Text("No comments").awFont(AwFont.UI.body).foregroundStyle(Color.aw.railText)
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
        .background(Color.aw.surface.chrome, in: RoundedRectangle(cornerRadius: AwRadius.button))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.button)
                .strokeBorder(Color.aw.border2)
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
                    .awFont(AwFont.UI.sectionHead)
                    .accessibilityAddTraits(.isHeader)
                if let identity {
                    Text("Verify the connection for @\(identity.accountLogin) on \(identity.host) to see this pull request.")
                        .awFont(AwFont.UI.body)
                        .foregroundStyle(Color.aw.railText)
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
