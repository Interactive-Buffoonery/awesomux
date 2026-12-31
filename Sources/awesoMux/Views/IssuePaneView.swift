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

    @State var position = ScrollPosition()
    @State var offset = 0.0
    @State private var isGestureScrolling = false
    @State var restoredOffset = false
    @State var refreshPosition: IssueViewPosition?
    @State var credentialChecked = false
    @State var load: Load?

    struct Load: Equatable {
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

    var profile: SourceControlProfile? { IssueDocumentOpener.profile(for: model.identity) }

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
                        .awFont(AwFont.Interface.body)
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
                                .awFont(AwFont.Interface.sectionHead)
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
        .background(Color.awesoMux.surface.chrome)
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
                .foregroundStyle(Color.awesoMux.railText)
            Text(model.identity.tabTitle)
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text)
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
