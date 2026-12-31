import AwesoMuxCore
import Foundation

/// The main-actor reaction to a finished branch-diff render.
///
/// Split out of `showBranchChangesForActivePane` because the ORDER encoded here
/// is the correctness story, and inside a detached task's completion closure
/// nothing can observe it. Two rules, neither obvious from the call site:
///
/// 1. Bytes that reached disk are registered as awesoMux's own write *before*
///    any gate that can discard this run.
/// 2. A menu-started open follows the pane's current workspace; a tab-started
///    Refresh replaces that originating tab in its current workspace.
@MainActor
enum BranchChangesCompletion {
    /// - Parameter alert: injected rather than called directly because the
    ///   production alert is a modal `NSAlert`, which a test process cannot run.
    /// - Parameter originatingDocumentID: the branch-changes tab whose Refresh
    ///   started this run, when a tab did. If that tab is gone by the time the
    ///   render lands, the bytes are still finalized but no tab opens — closing
    ///   a tab mid-refresh must not resurrect it. Nil (menu, palette, command
    ///   palette) always opens.
    /// - Parameter refreshWasSuperseded: called when this run cancelled a tab's
    ///   own Refresh and then opened somewhere other than that still-open tab,
    ///   so the click the user made is visibly accounted for.
    static func apply(
        _ result: Result<OpenedBranchChanges, BranchChangesFailure>,
        source: (TerminalPane.ID, Int),
        originatingDocumentID: DocumentPane.ID? = nil,
        target: (SessionStore, BranchChangesCoordinator),
        completeWrite: (URL) -> Void,
        alert: (BranchChangesFailure) -> Void,
        comparisonDidChange: ((BranchChangesIdentity) -> Void)? = nil,
        refreshWasSuperseded: ((BranchChangesIdentity) -> Void)? = nil,
        requestFocus: ((DocumentPane.ID, TerminalSession.ID) -> Void)? = nil,
        didApply: (() -> Void)? = nil,
        announce: Bool = true
    ) {
        let (paneID, ticket) = source
        let (store, coordinator) = target
        finalizeWrite(
            result,
            ticket: ticket,
            coordinator: coordinator,
            completeWrite: completeWrite
        )
        guard coordinator.isCurrent(ticket, paneID: paneID) else { return }
        // Same silence as `.superseded` below, and for the same reason: the
        // write is done, and there is no longer a surface this run belongs to.
        if let originatingDocumentID, !store.containsDocumentTab(originatingDocumentID) { return }

        switch result {
        case .failure(.superseded):
            // A newer invocation owns the slot and wrote it. Silent by design:
            // this run has no bytes on disk to open a tab onto, and the run that
            // does is the one the user is waiting for.
            return
        case .success(let opened):
            // The pane the diff was taken from has to still be there: the tab's
            // send/stage target is that pane, and the document's whole claim is
            // "these are the changes in THAT terminal". Resolved by pane id
            // across the store rather than against the workspace the press came
            // from — "Move Pane to New Workspace" keeps the pane id and changes
            // its owner, so a moved-but-live pane would otherwise be reported
            // closed and get no tab at all.
            guard let ownerID = store.sessionIDContainingPane(paneID) else {
                alert(.paneClosed)
                return
            }
            guard
                let applied = applyDocument(
                    opened, paneID: paneID, ownerID: ownerID, originatingDocumentID: originatingDocumentID, store: store)
            else { return }
            didApply?()
            requestFocus?(applied.tabID, applied.ownerID)
            guard announce else { return }
            let supersededTab = coordinator.supersededRefreshTab(for: paneID)
            if let supersededTab, supersededTab != applied.tabID, store.containsDocumentTab(supersededTab) {
                refreshWasSuperseded?(opened.identity)
                TerminalAccessibilityAnnouncer.announce(
                    String(
                        localized: "Refresh canceled. Branch changes opened in another tab.",
                        comment:
                            "VoiceOver announcement when Show Branch Changes cancels a tab's in-flight Refresh and opens its newer comparison in a different tab"
                    )
                )
            } else if applied.comparisonChanged {
                comparisonDidChange?(opened.identity)
                TerminalAccessibilityAnnouncer.announce(
                    String(
                        localized: "Comparison changed.",
                        comment:
                            "VoiceOver announcement when Refresh updates an open branch diff to a different branch, base, or repository comparison"
                    )
                )
            } else {
                announceSuccess(refresh: originatingDocumentID != nil)
            }
        case .failure(let failure):
            alert(failure)
        }
    }

    private struct AppliedDocument {
        let tabID: DocumentPane.ID
        let ownerID: TerminalSession.ID
        let comparisonChanged: Bool
    }
    private static func applyDocument(
        _ opened: OpenedBranchChanges, paneID: TerminalPane.ID, ownerID: TerminalSession.ID, originatingDocumentID: DocumentPane.ID?,
        store: SessionStore
    ) -> AppliedDocument? {
        let tabID: DocumentPane.ID
        let documentOwnerID: TerminalSession.ID
        let comparisonChanged: Bool
        if let originatingDocumentID {
            guard
                let replacement = store.replaceBranchChangesDocumentPane(
                    documentID: originatingDocumentID,
                    fileURL: opened.fileURL,
                    identity: opened.identity
                )
            else {
                return nil
            }
            tabID = originatingDocumentID
            documentOwnerID = replacement.sessionID
            comparisonChanged = replacement.comparisonChanged
        } else if let openedTabID = store.openDocumentPane(
            fileURL: opened.fileURL,
            in: ownerID,
            associatedWith: paneID,
            branchChangesIdentity: opened.identity
        ) {
            tabID = openedTabID
            documentOwnerID = ownerID
            comparisonChanged = false
        } else {
            // The workspace went away while the diff ran. No alert — there
            // is nothing left to act on, and the user closed it themselves —
            // but silence would read as a dead command to anyone listening.
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "The workspace closed before the changes could open.",
                    comment:
                        "VoiceOver announcement when a rendered branch diff has no workspace left to open into"
                )
            )
            return nil
        }
        return AppliedDocument(tabID: tabID, ownerID: documentOwnerID, comparisonChanged: comparisonChanged)
    }
    private static func announceSuccess(refresh: Bool) {
        let announcement =
            if !refresh {
                String(
                    localized: "Branch changes opened.",
                    comment:
                        "VoiceOver announcement after a rendered branch diff opens in a document tab"
                )
            } else {
                String(
                    localized: "Branch changes refreshed.",
                    comment:
                        "VoiceOver announcement after an open branch diff refreshes in place"
                )
            }
        TerminalAccessibilityAnnouncer.announce(
            announcement
        )
    }
    static func finalizeWrite(
        _ result: Result<OpenedBranchChanges, BranchChangesFailure>,
        ticket: Int,
        coordinator: BranchChangesCoordinator,
        completeWrite: (URL) -> Void
    ) {
        // Unconditional, and ahead of every gate below. The slot claim stops a
        // superseded run writing to the SAME slot, but two runs on one pane can
        // render into different slots — a branch switch between presses changes
        // the key — so a run whose UI reaction is about to be discarded can
        // still have put bytes on disk. Unregistered, those bytes make the
        // watcher on whatever tab already holds that file report awesoMux's own
        // rewrite as somebody else's edit, announced aloud to the one user who
        // has no way to check.
        // Gated by ticket so a stale completion arriving AFTER the current one
        // cannot re-register the path with older bytes than disk holds — the
        // mirror image of the unregistered-write bug the unconditional record
        // would reintroduce.
        if case .success(let opened) = result, let source = opened.source {
            if coordinator.shouldRegister(ticket, for: opened.fileURL) {
                DocumentPaneView.selfWriteRegistry.record(
                    fileURL: opened.fileURL,
                    source: source
                )
            }
            completeWrite(opened.fileURL)
        }
    }
}
