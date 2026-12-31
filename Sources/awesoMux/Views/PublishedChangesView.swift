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

    struct Request: Equatable {
        let id = UUID()
        let revision: PublishedChangesRevision
        let comparison: PublishedChangesComparison
        let expectedFileCount: Int?
    }

    @State var request: Request?
    @State var explicitlyRequestedRevision: PublishedChangesRevision?
    @State var pinned: PublishedChangesRevision?
    @State var snapshot: PublishedChangesSnapshot?
    @State var attemptedRequest: Request?
    @State var loadedKey: SummaryKey?
    @State var history: PublishedChangesHistory.Record?
    @State var loadError: String?
    @State var isLoading = false
    @State var sinceLastLook = false
    @State var reviewThreadsExpanded = false
    @State var threadViewer = UUID()
    @State var threadJump: ReviewJump?

    var revision: PublishedChangesRevision? {
        guard let summary = feed.summary else { return nil }
        return PublishedChangesRevision(base: summary.baseOID, head: summary.headOID)
    }

    var summaryKey: SummaryKey? {
        guard let summary = feed.summary, let credential = feed.verifiedCredentialGeneration else { return nil }
        return SummaryKey(providerID: summary.id, credential: credential)
    }

    private struct TaskKey: Equatable {
        let request: Request?
        let isVisible: Bool
    }

    struct SummaryKey: Equatable {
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
                .awFont(AwFont.Interface.label)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.awesoMux.surface.hover)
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
            .awFont(AwFont.Interface.label)
            .foregroundStyle(Color.awesoMux.text)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.awesoMux.surface.hover, in: RoundedRectangle(cornerRadius: AwRadius.pill))
            .fixedSize()
    }

    @ViewBuilder
    private var revisionLabel: some View {
        if let snapshot = visibleSnapshot {
            Text("\(String(snapshot.from.prefix(7))) → \(String(snapshot.destination.prefix(7)))")
                .awFont(AwFont.Mono.pill)
                .foregroundStyle(Color.awesoMux.text2)
                .lineLimit(1)
                .help("\(snapshot.from) → \(snapshot.destination)")
        } else if let pinned {
            Text(String(pinned.head.prefix(7)))
                .awFont(AwFont.Mono.pill)
                .foregroundStyle(Color.awesoMux.text2)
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
                        .foregroundStyle(Color.awesoMux.text2)
                }
            }
        }
        .awFont(AwFont.Interface.label)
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
