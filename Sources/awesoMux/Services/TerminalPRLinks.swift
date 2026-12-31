import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

enum TerminalPRDestination: String {
    case ask, app, browser

    static func key(for host: String) -> String { "terminalPullRequestDestination." + host }

    static func preference(for host: String) -> Binding<Self> {
        let key = key(for: host)
        return Binding(
            get: { Self(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .ask },
            set: { UserDefaults.standard.set($0.rawValue, forKey: key) }
        )
    }
}

struct TerminalPRLink {
    let host: String
    let repository: String
    let number: Int
    let url: URL

    @MainActor
    init?(_ url: URL, profiles: SourceControlProfiles = .shared) {
        self.init(recognizing: url)
        guard profiles.profiles.contains(where: { $0.host == host }) else { return nil }
    }

    init?(recognizing url: URL) {
        guard URLClassifier.classify(url) == .openDirect,
            let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
            parts.query == nil, parts.fragment == nil, let name = parts.host
        else { return nil }
        let host = name.lowercased() + (parts.port.flatMap { $0 == 443 ? nil : ":\($0)" } ?? "")
        let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard SourceControlRemote.normalizedHost(host) == host,
            path.count == 5, path.first == "", path[3] == "pull",
            let repo = SourceControlRemote.normalizedSlug("\(path[1])/\(path[2])"),
            let number = Int(path[4]), number > 0, String(number) == path[4],
            let canonical = URL(string: "https://\(host)/\(repo)/pull/\(number)")
        else { return nil }
        self.host = host
        self.repository = repo
        self.number = number
        self.url = canonical
    }

    @MainActor
    func identity(in profiles: SourceControlProfiles = .shared) -> PullRequestIdentity? {
        guard let target = try? profiles.resolve(remote: "https://\(host)/\(repository)"),
            target.profile.host == host, target.slug == repository, let account = target.profile.expectedAccount
        else { return nil }
        return PullRequestIdentity(
            profileID: target.profile.id, host: host, accountID: account.id,
            accountLogin: account.login, repository: repository, number: number)
    }
}

@MainActor
@Observable
final class TerminalPRLinks {
    static let shared = TerminalPRLinks()

    private struct State {
        let terminal: String
        let host: String?
        var linked: [URL] = []
        var detected: [URL] = []
        var dismissed: Set<URL> = []
    }

    private var states: [UUID: State] = [:]
    @ObservationIgnored private var choosing = false

    func retainPanes(_ live: Set<UUID>) {
        for id in states.keys where !live.contains(id) { states[id] = nil }
    }

    private func state(_ pane: TerminalPane) -> State {
        if let state = states[pane.id], state.terminal == pane.terminalSessionID.rawValue, state.host == pane.remotePresentationHost {
            return state
        }
        return State(terminal: pane.terminalSessionID.rawValue, host: pane.remotePresentationHost)
    }

    func links(session: TerminalSession, pane: TerminalPane) -> [URL] {
        var result = state(pane).linked
        for tab in session.layout.firstDocumentGroup?.tabs ?? [] where tab.associatedTerminalPaneID == pane.id {
            if let url = tab.pullRequestIdentity?.webURL, !result.contains(url), !state(pane).dismissed.contains(url) {
                result.append(url)
            }
        }
        return result
    }

    func candidate(session: TerminalSession, pane: TerminalPane) -> URL? {
        let linked = links(session: session, pane: pane)
        return state(pane).detected.first { !linked.contains($0) }
    }

    func detect(_ candidates: [URL], pane: TerminalPane) {
        guard !candidates.isEmpty else { return }
        var entry = state(pane)
        let detected = candidates.reversed().compactMap { TerminalPRLink(recognizing: $0)?.url }
            .filter { !entry.dismissed.contains($0) && !entry.linked.contains($0) }
        guard !detected.isEmpty, detected != entry.detected else { return }
        entry.detected = detected
        states[pane.id] = entry
    }

    private func liveTarget(session: TerminalSession, pane: TerminalPane, store: SessionStore) -> (TerminalSession, TerminalPane)? {
        guard let live = store.session(id: session.id), let current = live.layout.pane(id: pane.id),
            current.terminalSessionID == pane.terminalSessionID, current.remotePresentationHost == pane.remotePresentationHost
        else { return nil }
        return (live, current)
    }

    func promptToLink(session: TerminalSession, pane: TerminalPane, store: SessionStore) async {
        var value: String?
        var detail = String(
            localized: "Paste a pull request URL to keep it on this agent’s card.",
            comment: "Instructions in the dialog for linking a pull request.")
        while case .selection(let input) = await PullRequestSelectionPrompt.choose(
            detail: detail, initialValue: value, mode: .link)
        {
            guard let (live, current) = liveTarget(session: session, pane: pane, store: store) else { return }
            let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: text), let target = TerminalPRLink(recognizing: url) {
                link(target.url, session: live, pane: current)
                return
            }
            value = text
            detail = String(
                localized: "Enter a full HTTPS pull request URL ending in /pull/123.",
                comment: "Invalid pull request URL. Keep the example path literal.")
        }
    }

    func link(_ url: URL, session: TerminalSession, pane: TerminalPane) {
        guard let link = TerminalPRLink(recognizing: url) else { return }
        var entry = state(pane)
        if !entry.linked.contains(link.url) { entry.linked.insert(link.url, at: 0) }
        entry.detected.removeAll { $0 == link.url }
        entry.dismissed.remove(link.url)
        states[pane.id] = entry
    }

    func unlink(_ url: URL, session: TerminalSession, pane: TerminalPane) {
        var entry = state(pane)
        entry.linked.removeAll { $0 == url }
        entry.dismissed.insert(url)
        entry.detected.removeAll { $0 == url }
        states[pane.id] = entry
    }

    func isVisible(_ url: URL, session: TerminalSession, pane: TerminalPane) -> Bool {
        guard let tab = session.layout.firstDocumentGroup?.selectedTab else { return false }
        return tab.associatedTerminalPaneID == pane.id && tab.pullRequestIdentity?.webURL == url
    }

    func toggle(_ url: URL, session: TerminalSession, pane: TerminalPane, store: SessionStore) {
        guard let (live, current) = liveTarget(session: session, pane: pane, store: store) else { return }
        if isVisible(url, session: live, pane: current), let tab = live.layout.firstDocumentGroup?.selectedTab {
            link(url, session: live, pane: current)
            _ = PullRequestDraftCloseGuard.closeTab(tab, in: live.id, store: store)
        } else {
            store.selectedSessionID = live.id
            store.setActivePane(id: current.id, in: live.id)
            open(url, session: live, pane: current, store: store)
        }
    }

    static func recognizedIssue(_ url: URL) -> IssueIdentity? {
        guard URLClassifier.classify(url) == .openDirect, let issue = IssueIdentity(url: url),
            issue.host == "github.com" || SourceControlProfiles.shared.profiles.contains(where: { $0.host == issue.host })
        else { return nil }
        return issue
    }

    func open(_ url: URL, session: TerminalSession, pane: TerminalPane, store: SessionStore) {
        guard let (_, current) = liveTarget(session: session, pane: pane, store: store) else { return }
        if let issue = Self.recognizedIssue(url) {
            store.openIssuePane(IssueDocumentOpener.bound(issue), in: session.id, associatedWith: current.id)
            return
        }
        guard let identity = TerminalPRLink(url)?.identity() else {
            guard let target = TerminalPRLink(recognizing: url) else { return }
            AppDialog.notice(
                String(localized: "Connect to \(target.host)", comment: "Connection prompt title containing a GitHub host name."),
                String(
                    localized: "Verify an account on this Mac to open this pull request in awesoMux.",
                    comment: "Explains why opening a linked pull request requires a connection."),
                actionTitle: String(localized: "Set Up Connection…")
            ) {
                NotificationCenter.default.post(name: .openSourceControlSettings, object: target.host)
            }
            return
        }
        if store.openPullRequestPane(identity, in: session.id, associatedWith: pane.id) != nil {
            link(url, session: session, pane: current)
            TerminalAccessibilityAnnouncer.announce(String(localized: "Pull request opened."))
        }
    }

}

extension TerminalPRLinks {
    func route(
        _ url: URL, sessionID: UUID, paneID: UUID, store: SessionStore, destination: TerminalPRDestination? = nil,
        browserSettings: TerminalBrowserSettingsModel? = nil, localDestination: TerminalConfig.LocalLinkDestination? = nil
    ) async {
        guard URLClassifier.classify(url) == .openDirect else {
            GhosttyRuntime.openURL(url)
            return
        }
        // A local dev server's path can look like a pull request. Only a connected host is one, and an explicit choice wins.
        let opensLocally =
            Self.isLocalWebLink(url)
            && (localDestination != nil || (Self.recognizedIssue(url) == nil && TerminalPRLink(url) == nil))
        let issue = opensLocally ? nil : Self.recognizedIssue(url)
        let pull = opensLocally ? nil : TerminalPRLink(recognizing: url)
        guard let host = issue?.host ?? pull?.host, let repository = issue?.repository ?? pull?.repository,
            let number = issue?.number ?? pull?.number
        else {
            guard Self.isLocalWebLink(url),
                let session = store.session(id: sessionID), let pane = session.layout.pane(id: paneID), pane.isLocalBrowserSource,
                let browserSettings, browserSettings.canOpen(from: store)
            else {
                GhosttyRuntime.openURL(url)
                return
            }
            await routeLocalLink(
                url, source: LinkSource(session: session, pane: pane, store: store), settings: browserSettings, override: localDestination)
            return
        }
        guard let session = store.session(id: sessionID), let pane = session.layout.pane(id: paneID) else { return }
        let prompt = LinkPrompt(
            host: host, repository: repository, number: number, isIssue: issue != nil, needsSetup: issue == nil && pull?.identity() == nil)
        await route(url, prompt: prompt, destination: destination, source: LinkSource(session: session, pane: pane, store: store))
    }

    private struct LinkPrompt {
        let host: String
        let repository: String
        let number: Int
        let isIssue: Bool
        let needsSetup: Bool
    }

    private struct LinkSource {
        let session: TerminalSession
        let pane: TerminalPane
        let store: SessionStore
    }

    private func route(_ url: URL, prompt: LinkPrompt, destination: TerminalPRDestination?, source: LinkSource) async {
        let host = prompt.host
        let needsSetup = prompt.needsSetup
        let session = source.session
        let pane = source.pane
        let store = source.store
        let preference = TerminalPRDestination.preference(for: host)
        var choice = destination ?? preference.wrappedValue
        if choice == .ask || (choice == .app && needsSetup) {
            guard !choosing, let window = AppDialog.sheetOwner else { return }
            choosing = true
            defer { choosing = false }
            guard await AppDialog.waitForSheetSlot(on: window) else { return }
            var linkOnly = false
            let panel = AwModal(
                title: !prompt.isIssue ? PullRequestSelectionPrompt.Mode.checkout.title : PullRequestSelectionPrompt.Mode.issue.title
            ) { finish in
                TerminalPRChooser(
                    host: host, repository: prompt.repository, number: prompt.number, needsSetup: needsSetup,
                    linkOnly: {
                        linkOnly = true
                        finish(.OK)
                    },
                    complete: { destination, remember in
                        choice = destination
                        if remember && destination != .ask { preference.wrappedValue = destination }
                        finish(destination == .ask ? .cancel : .OK)
                    }
                ).dialogAppearance()
            }
            guard await panel.run(on: window) == .OK else { return }
            if linkOnly || (choice == .app && needsSetup) {
                guard let (live, current) = liveTarget(session: session, pane: pane, store: store) else { return }
                link(url, session: live, pane: current)
                if !linkOnly {
                    NotificationCenter.default.post(name: .openSourceControlSettings, object: host)
                }
                return
            }
        }
        open(url, destination: choice, source: source)
    }

    private func open(_ url: URL, destination: TerminalPRDestination, source: LinkSource) {
        switch destination {
        case .browser: GhosttyRuntime.openURL(url)
        case .app: open(url, session: source.session, pane: source.pane, store: source.store)
        case .ask: break
        }
    }
    static func isLocalWebLink(_ url: URL) -> Bool {
        URLClassifier.classify(url) == .openDirect && TerminalPane.loopbackBrowserOrigin(url.absoluteString) != nil
    }

    private func routeLocalLink(
        _ url: URL, source: LinkSource,
        settings: TerminalBrowserSettingsModel, override: TerminalConfig.LocalLinkDestination?
    ) async {
        let store = source.store
        let pane = source.pane
        let sessionID = source.session.id
        var request = TerminalBrowserSettingsModel.SetupRequest(
            workspaceID: sessionID, paneID: pane.id, selectionRevision: store.selectionRevision, reopening: false,
            url: url, terminalSessionID: pane.terminalSessionID)
        guard request.source(in: store) != nil else { return }

        var choice = override ?? settings.localLinkDestination
        var remember = false
        if choice == .ask {
            guard !choosing, let window = AppDialog.sheetOwner else { return }
            choosing = true
            defer { choosing = false }
            guard await AppDialog.waitForSheetSlot(on: window), request.source(in: store) != nil else { return }
            let panel = AwModal(
                title: String(localized: "Open Local Link", comment: "Title of the local terminal link destination sheet.")
            ) { finish in
                TerminalLocalLinkChooser(url: url) { destination, shouldRemember in
                    choice = destination
                    remember = shouldRemember
                    finish(destination == .ask ? .cancel : .OK)
                }.dialogAppearance()
            }
            guard await panel.run(on: window) == .OK, request.source(in: store) != nil else { return }
        }
        switch choice {
        case .terminalBrowser:
            request.remember = remember
            settings.requestOpen(request)
        case .defaultBrowser:
            if NSWorkspace.shared.open(url), remember {
                settings.rememberAfterOpening(.defaultBrowser)
            }
        case .ask: break
        }
    }
}
