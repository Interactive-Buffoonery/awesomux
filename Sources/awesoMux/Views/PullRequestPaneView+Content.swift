import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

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
        .foregroundStyle(Color.awesoMux.text)
        .background(Color.awesoMux.surface.window)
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
            .foregroundStyle(Color.awesoMux.railText)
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
        .background(Color.awesoMux.surface.chrome)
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
                    Text(problemTitle(problem)).awFont(AwFont.Interface.sectionHead)
                    Text(problemDetail(problem)).awFont(AwFont.Interface.body)
                    Button("Refresh") { currentFeed?.refresh() }.awButtonStyle(.primary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(AwSpacing.panelPadding)
            }
        } else if currentFeed?.isRefreshing == true || (currentFeed?.lastUpdated == nil && refreshRequest != nil) {
            ProgressView("Loading pull request")
                .awFont(AwFont.Interface.body)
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

    func dismissFind() {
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
        case .open: summary.isDraft ? Color.awesoMux.railText : Color.awesoMux.status.output
        case .closed: Color.awesoMux.status.needs
        case .merged: Color.awesoMux.mauve
        }
    }
}
