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
    @AccessibilityFocusState var pullRequestFocused: Bool
    @AccessibilityFocusState var reviewFocused: Bool
    @FocusState var reviewKeyFocused: Bool
    @Environment(\.awTextScale) var textScale
    @State var feed: PullRequestFeed?
    @State var documentSearch = DocumentSearch()
    @State var viewer = UUID()
    @State var startedRefreshRequest: UUID?
    @State var refreshBaseline: UUID?
    @State var reviewedRevision: PullRequestPaneReviewedRevisions.Entry?
    @State var activeMerge: PullRequestWriteTarget?
    @State var mergePresentations = PullRequestMergePresentations.shared
    @State var activeReview: PullRequestWriteTarget?
    @State var pendingReviewRefresh: PullRequestReviewDraftStore.Key?
    @State private var initialReviewLine: UUID?
    @State private var publishedReviewSnapshot: PublishedChangesSnapshot?
    @State var reviewDrafts = PullRequestReviewDraftStore.shared
    @State var reviewJump: PublishedChangesView.ReviewJump?
    @State var changesActivation: PublishedChangesView.Activation?
    final class FocusTargets {
        weak var reader: NSView?
        weak var changes: NSView?
    }

    @State var focusTargets = FocusTargets()
    @State var scope: PullRequestViewState.View = .pullRequest
    @FocusState var changesFocused: Bool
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

    var profile: SourceControlProfile? {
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

    func initializeReviewedRevision() {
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

    func acceptPublishedRevision(_ snapshot: PublishedChangesSnapshot) {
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
    var activeReviewComposer: some View {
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

    var reviewPresented: Binding<Bool> {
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

    func beginLineReview(head: String, location: UnifiedPatch.Location) {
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

    func selectPublishedReviewSnapshot(_ snapshot: PublishedChangesSnapshot) {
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
