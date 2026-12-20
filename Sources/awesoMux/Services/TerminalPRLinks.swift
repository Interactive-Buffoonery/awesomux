import AppKit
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
        guard URLClassifier.classify(url) == .openDirect,
            let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
            parts.query == nil, parts.fragment == nil, let name = parts.host
        else { return nil }
        let host = name.lowercased() + (parts.port.flatMap { $0 == 443 ? nil : ":\($0)" } ?? "")
        let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard profiles.profiles.contains(where: { $0.host == host }),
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
        var detected: URL?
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
        guard let url = state(pane).detected, !links(session: session, pane: pane).contains(url) else { return nil }
        return url
    }

    func detect(_ candidates: [URL], pane: TerminalPane) {
        guard !candidates.isEmpty else { return }
        var entry = state(pane)
        for url in candidates.reversed() {
            guard let link = TerminalPRLink(url), !entry.dismissed.contains(link.url), !entry.linked.contains(link.url) else { continue }
            guard entry.detected != link.url else { return }
            entry.detected = link.url
            states[pane.id] = entry
            return
        }
    }

    func link(_ url: URL, session: TerminalSession, pane: TerminalPane) {
        guard let link = TerminalPRLink(url) else { return }
        var entry = state(pane)
        entry.linked.removeAll { $0 == link.url }
        entry.linked.insert(link.url, at: 0)
        if entry.detected == link.url { entry.detected = nil }
        entry.dismissed.remove(link.url)
        states[pane.id] = entry
    }

    func unlink(_ url: URL, session: TerminalSession, pane: TerminalPane) {
        var entry = state(pane)
        entry.linked.removeAll { $0 == url }
        entry.dismissed.insert(url)
        if entry.detected == url { entry.detected = nil }
        states[pane.id] = entry
    }

    func isVisible(_ url: URL, session: TerminalSession, pane: TerminalPane) -> Bool {
        guard let tab = session.layout.firstDocumentGroup?.selectedTab else { return false }
        return tab.associatedTerminalPaneID == pane.id && tab.pullRequestIdentity?.webURL == url
    }

    func toggle(_ url: URL, session: TerminalSession, pane: TerminalPane, store: SessionStore) {
        guard let live = store.session(id: session.id), let current = live.layout.pane(id: pane.id),
            current.terminalSessionID == pane.terminalSessionID, current.remotePresentationHost == pane.remotePresentationHost
        else { return }
        if isVisible(url, session: live, pane: current), let tab = live.layout.firstDocumentGroup?.selectedTab {
            link(url, session: live, pane: current)
            _ = PullRequestDraftCloseGuard.closeTab(tab, in: live.id, store: store)
        } else {
            store.selectedSessionID = live.id
            store.setActivePane(id: current.id, in: live.id)
            open(url, session: live, pane: current, store: store)
        }
    }

    func open(_ url: URL, session: TerminalSession, pane: TerminalPane, store: SessionStore) {
        guard let current = store.session(id: session.id)?.layout.pane(id: pane.id),
            current.terminalSessionID == pane.terminalSessionID, current.remotePresentationHost == pane.remotePresentationHost
        else { return }
        guard let target = TerminalPRLink(url), let identity = target.identity() else {
            AppDialog.notice(
                String(localized: "Can’t Open Pull Request"),
                String(localized: "Choose and verify a matching account in Source Control settings."),
                actionTitle: String(localized: "Source Control Settings")
            ) {
                NotificationCenter.default.post(name: .openSourceControlSettings, object: nil)
            }
            return
        }
        if store.openPullRequestPane(identity, in: session.id, associatedWith: pane.id) != nil {
            link(url, session: session, pane: current)
            TerminalAccessibilityAnnouncer.announce(String(localized: "Pull request opened."))
        }
    }

    func route(_ url: URL, sessionID: UUID, paneID: UUID, store: SessionStore) async {
        guard let target = TerminalPRLink(url) else { GhosttyRuntime.openURL(url); return }
        guard let session = store.session(id: sessionID), let pane = session.layout.pane(id: paneID) else { return }
        let preference = TerminalPRDestination.preference(for: target.host)
        var choice = preference.wrappedValue
        if choice == .ask || (choice == .app && target.identity() == nil) {
            guard !choosing, let window = AppDialog.sheetOwner else { return }
            choosing = true
            defer { choosing = false }
            guard await AppDialog.waitForSheetSlot(on: window) else { return }
            let panel = AwModal(title: String(localized: "Open Pull Request")) { finish in
                TerminalPRChooser(target: target, needsSetup: target.identity() == nil) { destination, remember in
                    choice = destination
                    if remember && destination != .ask { preference.wrappedValue = destination }
                    finish(destination == .ask ? .cancel : .OK)
                }.dialogAppearance()
            }
            guard await panel.run(on: window) == .OK else { return }
            if choice == .app && target.identity() == nil {
                link(url, session: session, pane: pane)
                NotificationCenter.default.post(name: .openSourceControlSettings, object: nil)
                return
            }
        }
        switch choice {
        case .browser: GhosttyRuntime.openURL(url)
        case .app: open(url, session: session, pane: pane, store: store)
        case .ask: break
        }
    }
}

private struct TerminalPRChooser: View {
    let target: TerminalPRLink
    let needsSetup: Bool
    let complete: (TerminalPRDestination, Bool) -> Void
    @State private var remember = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(target.host).awFont(AwFont.Mono.pill).foregroundStyle(Color.aw.text3)
            Text(verbatim: "\(target.repository) #\(target.number)").awFont(AwFont.UI.title)
            if needsSetup {
                Text(String(localized: "Verify your account on this Mac to open this pull request in awesoMux."))
                    .awFont(AwFont.UI.label).foregroundStyle(Color.aw.text2)
            } else {
                Toggle(String(localized: "Remember for pull requests on \(target.host)"), isOn: $remember)
                    .awFont(AwFont.UI.label)
            }
            ViewThatFits(in: .horizontal) {
                HStack { buttons }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .trailing, spacing: 8) { buttons }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }.dialogSurface(width: 490)
    }

    @ViewBuilder private var buttons: some View {
        Button(String(localized: "Cancel")) { complete(.ask, false) }.keyboardShortcut(.cancelAction).awButtonStyle(.ghost)
        Button(String(localized: "Open in Browser")) { complete(.browser, remember) }.awButtonStyle(.ghost)
        Button(needsSetup ? String(localized: "Set Up Connection…") : String(localized: "Open in awesoMux")) {
            complete(.app, remember)
        }.keyboardShortcut(.defaultAction).awButtonStyle(.primary)
    }
}
