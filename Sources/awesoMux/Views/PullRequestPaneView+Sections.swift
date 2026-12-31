import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension PullRequestPaneView {

    func reader(_ feed: PullRequestFeed, _ summary: PullRequestSummary) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                readerSections(feed, summary)
            }
            .accessibilityLabel(Text(readerLabel))
            .scrollPosition($readerPosition)
            .onAppear {
                restoreReaderSection(proxy)
            }
            .onDisappear(perform: resetReaderTracking)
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
                updateReaderGeometry(old, new, feed: feed)
            }
        }
    }

    private func resetReaderTracking() {
        descriptionRendered = false
        pendingReaderRestore = nil
        tracksReaderSection = false
        firstVisibleReaderSection = nil
    }

    private func restoreReaderSection(_ proxy: ScrollViewProxy) {
        if initialScroll?.reader != nil {
            tracksReaderSection = restoredReaderOffset
        } else if let section = savedReaderSection {
            pendingReaderRestore = section
            proxy.scrollTo(section, anchor: .top)
        } else {
            tracksReaderSection = true
        }
    }

    private func updateReaderGeometry(_ old: ScrollGeometry, _ new: ScrollGeometry, feed: PullRequestFeed) {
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
                .awFont(AwFont.Interface.label)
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
            .foregroundStyle(Color.awesoMux.railText)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(repository)
        let number = Text("#\(String(summary.number))")
            .foregroundStyle(Color.awesoMux.railText)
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
        .awFont(AwFont.Interface.label)
    }

    func description(_ summary: PullRequestSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            descriptionIdentity(summary)

            Text(summary.title)
                .awFont(AwFont.Interface.sectionHead)
                .accessibilityAddTraits(.isHeader)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if let author = summary.author {
                Text(author)
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.railText)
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

    var descriptionDraftKey: PullRequestConversationDrafts.Key? {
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
            .awFont(AwFont.Interface.label)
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
