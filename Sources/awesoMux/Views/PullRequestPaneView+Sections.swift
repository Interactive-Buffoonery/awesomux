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

    func description(_ summary: PullRequestSummary) -> some View {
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

    var footer: some View {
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

    var rule: some View { Rectangle().fill(Color.aw.border2).frame(height: 1).accessibilityHidden(true) }
}

extension PullRequestPaneView {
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
