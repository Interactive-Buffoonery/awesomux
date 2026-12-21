import AppKit
import AwesoMuxCore

@MainActor
enum PullRequestDraftCloseGuard {
    static var hasUnsentDrafts: Bool {
        PullRequestConversationDrafts.shared.hasDirtyDrafts() || !PullRequestAgentDrafts.shared.text.isEmpty
            || PullRequestReviewDraftStore.shared.hasDirtyDrafts()
            || PullRequestReviewDraftStore.shared.hasUncertainWrites()
            || PullRequestMergePresentations.shared.needsCloseWarning()
            || PullRequestMergePresentations.shared.hasDraft()
    }

    static var quitDetail: String {
        if PullRequestMergePresentations.shared.needsCloseWarning() {
            String(
                localized:
                    "GitHub may still be processing a merge or queue entry. Check the pull request on GitHub before trying again. Quitting discards unsent drafts."
            )
        } else if PullRequestReviewDraftStore.shared.hasUncertainWrites() {
            String(
                localized:
                    "Quitting discards unsent drafts and clears the app’s pending review status. Check the previous review on GitHub before submitting again."
            )
        } else {
            String(localized: "Quitting will discard unsent pull request drafts.")
        }
    }

    static func permitsQuit() -> Bool {
        guard !hasInFlightWrites() else {
            showInFlightNotice()
            return false
        }
        return true
    }

    static func closeTab(_ tab: DocumentPane, in sessionID: TerminalSession.ID, store: SessionStore) -> Bool {
        guard store.session(id: sessionID)?.layout.firstDocumentGroup?.tab(id: tab.id) != nil else { return false }
        // Read the content window before a draft alert can take keyboard focus.
        // The tab close button refuses first responder, preserving the origin.
        let window = NSApp.awesoMuxPrimaryContentWindow
        let focusSuccessor =
            store.selectedSessionID == sessionID
            && (DocumentFocusHandoff.isDocumentChrome(window?.firstResponder) || DocumentSearch.focused(in: window) != nil)
        let identities = Set([tab.pullRequestIdentity].compactMap { $0 })
            .subtracting(openIdentities(in: store, excludingTabs: [tab.id]))
        guard allowsDiscard(identities),
            let live = store.session(id: sessionID)?.layout.firstDocumentGroup?.tab(id: tab.id),
            live.pullRequestIdentity == tab.pullRequestIdentity
        else { return false }
        store.closeDocumentPane(documentID: tab.id, in: sessionID, focusSuccessor: focusSuccessor)
        discardClosed(identities, in: store)
        return true
    }

    static func affectedIdentities(in sessions: [TerminalSession], store: SessionStore) -> Set<PullRequestIdentity> {
        let closingIDs = Set(sessions.map(\.id))
        return Set(sessions.flatMap(documents).compactMap(\.pullRequestIdentity))
            .subtracting(openIdentities(in: store, excludingSessions: closingIDs))
    }

    static func allowsDiscard(_ identities: Set<PullRequestIdentity>) -> Bool {
        if identities.contains(where: { hasInFlightWrites(for: $0) }) {
            showInFlightNotice()
            return false
        }
        let pendingMerge = identities.contains { PullRequestMergePresentations.shared.needsCloseWarning(for: $0) }
        let hasDrafts = identities.contains {
            PullRequestConversationDrafts.shared.hasDirtyDrafts(for: $0) || PullRequestAgentDrafts.shared.hasDrafts(for: $0)
                || PullRequestReviewDraftStore.shared.hasDirtyDrafts(for: $0)
                || PullRequestMergePresentations.shared.hasDraft(for: $0)
        }
        guard pendingMerge || hasDrafts else { return true }
        guard !confirming else { return false }
        confirming = true
        defer { confirming = false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText =
            pendingMerge
            ? String(localized: "Close while GitHub is processing a merge?")
            : String(localized: "Discard unsent pull request drafts?")
        alert.informativeText =
            pendingMerge
            ? String(localized: "Closing leaves any merge or queue entry with GitHub. Check the pull request on GitHub for its status.")
            : String(localized: "Closing will discard your unsent drafts for these pull requests.")
        if pendingMerge && hasDrafts {
            alert.informativeText += " " + String(localized: "Closing also discards unsent drafts.")
        }
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(
            withTitle: hasDrafts
                ? String(localized: "Discard Drafts and Close")
                : String(localized: "Close")
        )
        .hasDestructiveAction = hasDrafts
        return alert.runModal() == .alertSecondButtonReturn
            && !identities.contains(where: { hasInFlightWrites(for: $0) })
    }

    static func discardClosed(_ identities: Set<PullRequestIdentity>, in store: SessionStore) {
        let openDocumentIDs = Set(store.groups.flatMap(\.sessions).flatMap(documents).map(\.id))
        PullRequestPaneReviewedRevisions.byDocument = PullRequestPaneReviewedRevisions.byDocument.filter {
            openDocumentIDs.contains($0.key)
        }
        for identity in identities.subtracting(openIdentities(in: store)) {
            PullRequestMergePresentations.shared.discardDrafts(for: identity)
            guard PullRequestConversationDrafts.shared.discardDrafts(for: identity) else { continue }
            PullRequestAgentDrafts.shared.discard(for: identity)
            PullRequestReviewDraftStore.shared.discardDrafts(for: identity)
        }
    }

    private static func hasInFlightWrites(for identity: PullRequestIdentity? = nil) -> Bool {
        PullRequestConversationDrafts.shared.hasInFlightWrites(for: identity)
            || PullRequestReviewDraftStore.shared.hasInFlightWrites(for: identity)
            || PullRequestMergePresentations.shared.blocksClose(for: identity)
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
