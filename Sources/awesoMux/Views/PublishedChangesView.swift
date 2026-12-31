import AwesoMuxCore
import DesignSystem
import SwiftUI

struct PublishedChangesView: View {
    struct Activation: Equatable {
        let id = UUID()
        let providerID: String
        let credential: UUID
    }

    struct Viewport {
        let revision: PublishedChangesRevision
        let comparison: PublishedChangesComparison
        let showsHistory: Bool
        let patch: UnifiedPatchView.Viewport
    }

    struct ReviewJump: Equatable {
        let base: String
        let head: String
        let request: UnifiedPatchView.JumpRequest
        let providerURL: URL?
    }

    let identity: PullRequestIdentity
    let feed: PullRequestFeed
    var localWorkspace: TerminalSession?
    var isVisible = true
    var findRequest: Int = 0
    var reviewJump: ReviewJump?
    var onReviewLine: ((String, UnifiedPatch.Location) -> Void)?
    var onReviewSnapshot: ((PublishedChangesSnapshot) -> Void)?
    var onFocusableView: ((UnifiedPatchFindResponder) -> Void)?
    var activation: Activation?
    var onActivationConsumed: (Activation) -> Void = { _ in }
    var reviewedRevision: PublishedChangesRevision?
    var initialViewport: Viewport?
    var onViewportChanged: ((Viewport) -> Void)?
    var onLoadLatestRevision: ((PublishedChangesSnapshot) -> Void)?

    private struct Request: Equatable {
        let id = UUID()
        let revision: PublishedChangesRevision
        let comparison: PublishedChangesComparison
        let expectedFileCount: Int?
    }

    @State private var request: Request?
    @State private var explicitlyRequestedRevision: PublishedChangesRevision?
    @State private var pinned: PublishedChangesRevision?
    @State private var snapshot: PublishedChangesSnapshot?
    @State private var attemptedRequest: Request?
    @State private var loadedKey: SummaryKey?
    @State private var history: PublishedChangesHistory.Record?
    @State private var loadError: String?
    @State private var isLoading = false
    @State private var sinceLastLook = false
    @State private var reviewThreadsExpanded = false
    @State private var threadViewer = UUID()
    @State private var threadJump: ReviewJump?

    private var revision: PublishedChangesRevision? {
        guard let summary = feed.summary else { return nil }
        return PublishedChangesRevision(base: summary.baseOID, head: summary.headOID)
    }

    private var summaryKey: SummaryKey? {
        guard let summary = feed.summary, let credential = feed.verifiedCredentialGeneration else { return nil }
        return SummaryKey(providerID: summary.id, credential: credential)
    }

    private struct TaskKey: Equatable {
        let request: Request?
        let isVisible: Bool
    }

    private struct SummaryKey: Equatable {
        let providerID: String
        let credential: UUID
    }

    private var visibleSnapshot: PublishedChangesSnapshot? {
        guard let snapshot, let loadedKey, loadedKey == summaryKey,
            snapshot.credentialGeneration == loadedKey.credential
        else { return nil }
        return snapshot
    }

    private var newPush: Bool {
        guard let revision, let displayed = visibleSnapshot?.revision ?? pinned else { return false }
        return !revision.matches(displayed)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if summaryKey != nil {
                comparisonControls
                Divider()
            }
            if newPush {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Label("New push", systemImage: "arrow.up.circle")
                            .fixedSize()
                        Spacer(minLength: 0)
                        Button("Load Latest") { loadLatest() }
                            .fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Label("New push", systemImage: "arrow.up.circle")
                        Button("Load Latest") { loadLatest() }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .awFont(AwFont.UI.label)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.aw.surface.hover)
                Divider()
            }
            if let loadError, visibleSnapshot != nil {
                HStack {
                    statusRow(loadError, systemImage: "exclamationmark.circle")
                    Button("Retry") { retry() }
                        .padding(.trailing, 10)
                }
            }
            if let snapshot = visibleSnapshot {
                patchContent(snapshot)
            } else {
                emptyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDisappear { feed.setVisible(false, for: threadViewer) }
        .onChange(of: summaryKey, initial: true) { old, new in
            guard old != new || pinned == nil else { return }
            clear()
            guard let new, let revision else { return }
            history = PublishedChangesHistory.observe(identity: identity, providerID: new.providerID, revision: revision)
            pinned = (reviewJump == nil ? initialViewport?.revision : nil) ?? reviewedRevision ?? revision
            consumeActivation()
            if request == nil, let initialViewport, pinned == initialViewport.revision {
                select(initialViewport.comparison, showsHistory: initialViewport.showsHistory)
            }
        }
        .onChange(of: reviewJump) {
            threadJump = nil
        }
        .onChange(of: activation) { consumeActivation() }
        .task(id: TaskKey(request: request, isVisible: isVisible)) {
            guard isVisible, let request, let summaryKey, attemptedRequest != request, !Task.isCancelled else { return }
            await load(request, key: summaryKey)
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                publishedBadge
                revisionLabel
                    .fixedSize()
                Spacer(minLength: 2)
                headerActions
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    publishedBadge
                    Spacer(minLength: 2)
                    headerActions
                }
                revisionLabel
            }
            .padding(.vertical, 4)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
    }

    private var publishedBadge: some View {
        Text("Published")
            .awFont(AwFont.UI.label)
            .foregroundStyle(Color.aw.text)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.aw.surface.hover, in: RoundedRectangle(cornerRadius: AwRadius.pill))
            .fixedSize()
    }

    @ViewBuilder
    private var revisionLabel: some View {
        if let snapshot = visibleSnapshot {
            Text("\(String(snapshot.from.prefix(7))) → \(String(snapshot.destination.prefix(7)))")
                .awFont(AwFont.Mono.pill)
                .foregroundStyle(Color.aw.text2)
                .lineLimit(1)
                .help("\(snapshot.from) → \(snapshot.destination)")
        } else if let pinned {
            Text(String(pinned.head.prefix(7)))
                .awFont(AwFont.Mono.pill)
                .foregroundStyle(Color.aw.text2)
        }
    }

    @ViewBuilder
    private var headerActions: some View {
        if isLoading {
            ProgressView().controlSize(.small).accessibilityLabel("Loading published changes")
        }
        Button {
            feed.refresh()
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .buttonStyle(.plain)
        .help("Refresh Pull Request")
        .accessibilityLabel("Refresh Pull Request")
    }

    private var comparisonControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { comparisonModes }
                    .fixedSize()
                VStack(alignment: .leading, spacing: 4) { comparisonModes }
            }
            if sinceLastLook {
                Menu {
                    ForEach(PublishedChangesComparison.allCases) { item in
                        Button(title(for: item)) { select(item, showsHistory: true) }
                    }
                } label: {
                    Text(title(for: request?.comparison ?? .sinceReview))
                }
                .menuStyle(.borderlessButton)
                .lineLimit(1)
                if request?.comparison == .firstSeen, let when = history?.firstSeen.seenAt {
                    Text(when, format: .dateTime.year().month().day().hour().minute())
                        .foregroundStyle(Color.aw.text2)
                }
            }
        }
        .awFont(AwFont.UI.label)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var comparisonModes: some View {
        Button("Files") { select(.entire, showsHistory: false) }
            .disabled(!sinceLastLook)
        Button("Since last look") { select(.sinceReview, showsHistory: true) }
            .disabled(sinceLastLook)
    }
}

extension PublishedChangesView {
    @ViewBuilder
    private func patchContent(_ snapshot: PublishedChangesSnapshot) -> some View {
        if let fallback = snapshot.fallback {
            statusRow(fallbackExplanation(fallback), systemImage: "arrow.triangle.branch")
        } else if snapshot.comparison != .entire {
            statusRow(title(for: snapshot.comparison), systemImage: "clock")
        }
        if let reviewJump = threadJump ?? reviewJump, jump(for: snapshot) == nil {
            HStack {
                statusRow(
                    String(localized: "That review line is unavailable in this comparison."),
                    systemImage: "arrow.turn.down.right")
                if let url = reviewJump.providerURL {
                    Link("Open Thread", destination: url)
                        .fixedSize()
                        .padding(.trailing, 10)
                }
            }
        }
        if snapshot.patch.isTruncated {
            statusRow(
                String(localized: "This comparison is incomplete. Open the pull request for the full patch."),
                systemImage: "exclamationmark.circle")
        }
        if snapshot.patch.files.isEmpty {
            VStack {
                Spacer()
                Text(snapshot.patch.isTruncated ? "No files available in this comparison" : "No changed files")
                    .awFont(AwFont.UI.label)
                Spacer()
            }
        } else {
            UnifiedPatchView(
                patch: snapshot.patch,
                publishedHead: snapshot.comparison == .entire ? snapshot.destination : nil,
                jumpRequest: jump(for: snapshot),
                findRequest: findRequest,
                onReviewLine: canReview(snapshot) ? onReviewLine : nil,
                onFocusableView: onFocusableView,
                initialViewport: initialViewport.flatMap {
                    $0.revision == snapshot.revision && $0.comparison == request?.comparison ? $0.patch : nil
                },
                onViewportChanged: { viewport in
                    guard let request, attemptedRequest == request, !isLoading else { return }
                    onViewportChanged?(
                        Viewport(
                            revision: snapshot.revision,
                            comparison: request.comparison,
                            showsHistory: sinceLastLook,
                            patch: viewport
                        )
                    )
                }
            )
        }
        if snapshot.comparison == .entire, snapshot.destination == feed.summary?.headOID {
            reviewThreads(snapshot)
        }
        if sinceLastLook {
            Button {
                markReviewed(snapshot)
            } label: {
                ViewThatFits(in: .horizontal) {
                    Text("Mark Reviewed Locally")
                        .fixedSize()
                    Image(systemName: "checkmark.circle")
                }
            }
            .accessibilityLabel("Mark Reviewed Locally")
            .disabled(!canMarkReviewed(snapshot))
            .help("Save the displayed revision as your local review checkpoint")
            .awFont(AwFont.UI.label)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .trailing)
        }
    }

    private struct ThreadLocation: Identifiable {
        let id: String
        let location: UnifiedPatch.Location
        let providerURL: URL?
    }

    private func reviewThreads(_ snapshot: PublishedChangesSnapshot) -> some View {
        let context = PullRequestConversationContext(pullRequest: identity, feed: feed)
        let matching = feed.discussion.threads.compactMap { thread -> ThreadLocation? in
            guard thread.commitOID == snapshot.destination, !thread.isOutdated, let line = thread.line else { return nil }
            let side: UnifiedPatch.Side
            switch thread.diffSide {
            case "LEFT": side = .old
            case "RIGHT": side = .new
            default: return nil
            }
            let location = UnifiedPatch.Location(path: thread.path, side: side, line: line)
            guard patchLocation(for: location, in: snapshot.patch) != nil else { return nil }
            return ThreadLocation(id: thread.id, location: location, providerURL: thread.comments.first?.url)
        }
        return DisclosureGroup(isExpanded: $reviewThreadsExpanded) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(matching) { thread in
                        PullRequestReviewThreadCard(context: context, threadID: thread.id) {
                            threadJump = ReviewJump(
                                base: snapshot.revision.base, head: snapshot.destination,
                                request: UnifiedPatchView.JumpRequest(location: thread.location), providerURL: thread.providerURL
                            )
                        }
                    }
                    if feed.isLoadingDiscussion {
                        ProgressView(String(localized: "Loading review threads…")).controlSize(.small)
                    } else if feed.discussionProblem != nil {
                        Button(String(localized: "Retry Discussion")) { feed.reloadDiscussion() }
                            .awButtonStyle(.link)
                    } else if feed.hasMoreDiscussion {
                        Button(String(localized: "Load More Discussion")) { feed.loadMoreDiscussion() }
                            .awButtonStyle(.link)
                    } else if matching.isEmpty {
                        Text(String(localized: "No review threads on these lines"))
                            .awFont(AwFont.UI.meta)
                            .foregroundStyle(Color.aw.railText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
            }
            .frame(maxHeight: 215)
        } label: {
            Text(String(localized: "Review Threads"))
                .awFont(AwFont.UI.label)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .onChange(of: reviewThreadsExpanded, initial: true) { synchronizeThreadDemand() }
        .onChange(of: isVisible) { synchronizeThreadDemand() }
        .onDisappear { feed.setVisible(false, for: threadViewer) }
    }

    private func synchronizeThreadDemand() {
        let demand = isVisible && reviewThreadsExpanded
        feed.setVisible(demand, for: threadViewer)
        if demand {
            feed.setDetailDemand(.discussion, for: threadViewer)
            if feed.discussion == PullRequestDiscussion(), feed.hasMoreDiscussion {
                feed.loadMoreDiscussion()
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            if isLoading {
                Text("Loading published changes…")
            } else if let loadError {
                Text(loadError)
                Button("Retry") { retry() }
                Link("Open Pull Request in Browser", destination: identity.webURL)
            } else if summaryKey == nil {
                Text("Published changes are available after the pull request is verified.")
            } else {
                Text("No comparison loaded")
                Button("Load Changes") { retry() }
            }
            Spacer()
        }
        .awFont(AwFont.UI.label)
        .foregroundStyle(Color.aw.text2)
        .multilineTextAlignment(.center)
        .padding(16)
    }

    private func statusRow(_ message: String, systemImage: String) -> some View {
        Label(message, systemImage: systemImage)
            .awFont(AwFont.UI.label)
            .foregroundStyle(Color.aw.text2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
    }

    private func consumeActivation() {
        guard let activation, let summaryKey, let pinned else { return }
        onActivationConsumed(activation)
        guard activation.providerID == summaryKey.providerID, activation.credential == summaryKey.credential else { return }
        if request == nil, reviewJump == nil, let initialViewport, pinned == initialViewport.revision {
            select(initialViewport.comparison, showsHistory: initialViewport.showsHistory)
        } else if request == nil
            || (request?.comparison != .entire
                && reviewJump?.base == pinned.base && reviewJump?.head == pinned.head)
        {
            select(.entire, showsHistory: false)
        }
    }

    private func loadLatest() {
        guard let revision else { return }
        explicitlyRequestedRevision = revision
        pinned = revision
        select(.entire, showsHistory: false)
    }

    private func select(_ comparison: PublishedChangesComparison, showsHistory: Bool) {
        guard let pinned else { return }
        sinceLastLook = showsHistory
        let fileCount = revision.map { pinned.matches($0) } == true ? feed.summary?.changedFiles : nil
        request = Request(revision: pinned, comparison: comparison, expectedFileCount: fileCount)
    }

    private func retry() {
        select(request?.comparison ?? .entire, showsHistory: sinceLastLook)
    }
}

extension PublishedChangesView {
    private func load(_ request: Request, key: SummaryKey) async {
        guard self.request == request else { return }
        attemptedRequest = request
        isLoading = true
        loadError = nil
        defer {
            if self.request == request {
                isLoading = false
                if Task.isCancelled, summaryKey == key {
                    loadError = String(localized: "Loading published changes was interrupted.")
                }
            }
        }
        do {
            let localSource = await PublishedChangesLoader.localSource(
                workspace: localWorkspace, repository: feed.repository
            )
            try Task.checkCancellation()
            let result = try await PublishedChangesLoader.load(
                source: .init(
                    repository: feed.repository, number: feed.number, revision: request.revision,
                    localSource: localSource, credentialGeneration: key.credential
                ),
                expectedFileCount: request.expectedFileCount, comparison: request.comparison,
                firstSeen: history?.firstSeen, reviewed: history?.reviewed
            )
            guard self.request == request, summaryKey == key, !Task.isCancelled else { return }
            loadedKey = key
            snapshot = result
            if let explicitlyRequestedRevision, result.comparison == .entire, result.fallback == nil,
                result.revision.matches(explicitlyRequestedRevision),
                revision.map({ result.revision.matches($0) }) == true
            {
                onLoadLatestRevision?(result)
                self.explicitlyRequestedRevision = nil
            }
            if canReviewRevision(result) { onReviewSnapshot?(result) }
        } catch {
            guard self.request == request, summaryKey == key, !Task.isCancelled else { return }
            loadError = failureExplanation(error)
        }
    }

    private func clear() {
        request = nil
        explicitlyRequestedRevision = nil
        snapshot = nil
        attemptedRequest = nil
        loadedKey = nil
        pinned = nil
        history = nil
        loadError = nil
        isLoading = false
        threadJump = nil
    }

    private func jump(for snapshot: PublishedChangesSnapshot) -> UnifiedPatchView.JumpRequest? {
        guard snapshot.comparison == .entire, let reviewJump = threadJump ?? reviewJump,
            reviewJump.head == snapshot.destination, reviewJump.base == snapshot.revision.base,
            let location = patchLocation(for: reviewJump.request.location, in: snapshot.patch)
        else { return nil }
        return UnifiedPatchView.JumpRequest(location: location, id: reviewJump.request.id)
    }

    private func patchLocation(for provider: UnifiedPatch.Location, in patch: UnifiedPatch) -> UnifiedPatch.Location? {
        let matches = patch.files.compactMap { file -> UnifiedPatch.Location? in
            // GitHub stores the changed file path on both sides of a review.
            // A removed line in a rename belongs to that file's old path.
            guard file.path?.utf8.elementsEqual(provider.path.utf8) == true,
                let rawPath = provider.side == .old ? file.oldPath : file.newPath
            else { return nil }
            let location = UnifiedPatch.Location(path: rawPath, side: provider.side, line: provider.line)
            return file.row(at: location) != nil ? location : nil
        }
        return matches.count == 1 ? matches.first : nil
    }

    private func canReview(_ snapshot: PublishedChangesSnapshot) -> Bool {
        canReviewRevision(snapshot) && !isLoading && loadError == nil
    }

    private func canReviewRevision(_ snapshot: PublishedChangesSnapshot) -> Bool {
        snapshot.comparison == .entire && !snapshot.patch.isTruncated
            && summaryKey?.credential == snapshot.credentialGeneration
            && revision.map { snapshot.revision.matches($0) } == true
    }

    private func canMarkReviewed(_ snapshot: PublishedChangesSnapshot) -> Bool {
        !isLoading && loadError == nil && !snapshot.patch.isTruncated && snapshot.destination == snapshot.revision.head
            && summaryKey?.credential == snapshot.credentialGeneration
    }

    private func markReviewed(_ snapshot: PublishedChangesSnapshot) {
        guard canMarkReviewed(snapshot), let key = summaryKey else { return }
        history = PublishedChangesHistory.markReviewed(
            identity: identity, providerID: key.providerID, revision: snapshot.revision
        )
    }
}
