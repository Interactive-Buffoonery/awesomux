import AppKit
import AwesoMuxCore

@MainActor
enum PullRequestDraftCloseGuard {
    static var hasUnsentDrafts: Bool {
        PullRequestConversationDrafts.shared.hasDirtyDrafts() || !PullRequestAgentDrafts.shared.text.isEmpty
    }

    static var quitDetail: String {
        String(localized: "Quitting will discard unsent pull request drafts.")
    }

    static func permitsQuit() -> Bool {
        guard !PullRequestConversationDrafts.shared.hasInFlightWrites() else {
            showInFlightNotice()
            return false
        }
        return true
    }

    static func closeTab(_ tab: DocumentPane, in sessionID: TerminalSession.ID, store: SessionStore) -> Bool {
        guard store.session(id: sessionID)?.layout.firstDocumentGroup?.tab(id: tab.id) != nil else { return false }
        let identities = Set([tab.pullRequestIdentity].compactMap { $0 })
            .subtracting(openIdentities(in: store, excludingTabs: [tab.id]))
        guard allowsDiscard(identities),
            let live = store.session(id: sessionID)?.layout.firstDocumentGroup?.tab(id: tab.id),
            live.pullRequestIdentity == tab.pullRequestIdentity
        else { return false }
        store.closeDocumentPane(documentID: tab.id, in: sessionID)
        discardClosed(identities, in: store)
        return true
    }

    static func affectedIdentities(in sessions: [TerminalSession], store: SessionStore) -> Set<PullRequestIdentity> {
        let closingIDs = Set(sessions.map(\.id))
        return Set(sessions.flatMap(documents).compactMap(\.pullRequestIdentity))
            .subtracting(openIdentities(in: store, excludingSessions: closingIDs))
    }

    static func allowsDiscard(_ identities: Set<PullRequestIdentity>) -> Bool {
        if identities.contains(where: { PullRequestConversationDrafts.shared.hasInFlightWrites(for: $0) }) {
            showInFlightNotice()
            return false
        }
        guard
            identities.contains(where: {
                PullRequestConversationDrafts.shared.hasDirtyDrafts(for: $0) || PullRequestAgentDrafts.shared.hasDrafts(for: $0)
            })
        else { return true }
        guard !confirming else { return false }
        confirming = true
        defer { confirming = false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Discard unsent pull request drafts?")
        alert.informativeText = String(localized: "Closing will discard your unsent drafts for these pull requests.")
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Discard Drafts and Close")).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
            && !identities.contains(where: { PullRequestConversationDrafts.shared.hasInFlightWrites(for: $0) })
    }

    static func discardClosed(_ identities: Set<PullRequestIdentity>, in store: SessionStore) {
        for identity in identities.subtracting(openIdentities(in: store)) {
            guard PullRequestConversationDrafts.shared.discardDrafts(for: identity) else { continue }
            PullRequestAgentDrafts.shared.discard(for: identity)
        }
    }

    private static var confirming = false

    private static func showInFlightNotice() {
        AppDialog.notice(
            String(localized: "Pull request update in progress"),
            String(localized: "Wait for the update to finish before closing."))
    }

    private static func openIdentities(
        in store: SessionStore,
        excludingTabs: Set<DocumentPane.ID> = [],
        excludingSessions: Set<TerminalSession.ID> = []
    ) -> Set<PullRequestIdentity> {
        Set(
            store.groups.flatMap(\.sessions)
                .filter { !excludingSessions.contains($0.id) }
                .flatMap(documents)
                .filter { !excludingTabs.contains($0.id) }
                .compactMap(\.pullRequestIdentity))
    }

    private static func documents(_ session: TerminalSession) -> [DocumentPane] {
        session.layout.leaves.flatMap { leaf -> [DocumentPane] in
            guard case .documentGroup(let group) = leaf else { return [] }
            return group.tabs
        }
    }
}
