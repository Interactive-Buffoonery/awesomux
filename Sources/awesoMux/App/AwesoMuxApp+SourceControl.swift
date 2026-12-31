import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPIAccess
import DesignSystem
import SwiftUI
import UnicodeHygiene
import UniformTypeIdentifiers
import os
@preconcurrency import UserNotifications

extension AwesoMuxApp {
    /// Renders the active pane's branch diff to Markdown and opens it beside
    /// the terminal.
    ///
    /// The work is a detached task because it is two subprocesses and a render:
    /// everything it needs is copied out of the pane first, so a pane closing
    /// mid-render cannot be observed half-way, and the open is re-gated on the
    /// pane still existing when the result lands.
    func showBranchChangesForActivePane() {
        // Same first line as its neighbours: this command is gated on
        // `isAnySheetPresented`, so a stale wedge would leave it silently dead.
        // The gate and the heal stay on the menu/palette path only: the send
        // bar's Refresh button lives inside the window and cannot be clicked
        // while a sheet is up.
        healSheetWedgeBeforeGatedCommand()
        guard !isAnySheetPresented,
            let session = sessionStore.selectedSession,
            let pane = session.layout.pane(id: session.activePaneID)
        else {
            return
        }
        showBranchChanges(forPane: pane.id)
    }

    /// - Parameter completion: Called exactly once on every exit — the early
    ///   refusals here and, for a spawned run, the task's `defer`, which covers
    ///   cancellation, supersession, failure, and success alike. The value is
    ///   true only when the result opened or refreshed a document.
    func showBranchChanges(
        forPane paneID: TerminalPane.ID,
        originatingDocumentID: DocumentPane.ID? = nil,
        comparison: BranchChangesComparison = .branchAndEdits,
        expectedAutomaticCacheURL: URL? = nil,
        reportFailure: @escaping @MainActor (BranchChangesFailure) -> Void = { _ in },
        completion: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        let automatically = expectedAutomaticCacheURL != nil
        guard
            let (session, pane) = branchChangesTarget(
                paneID: paneID, automatically: automatically, reportFailure: reportFailure
            )
        else {
            completion(false)
            return
        }
        var focusIntent = automatically ? nil : documentTabActions.beginFocusIntent()
        // Latest-wins, on one ticket that orders both the pane's reaction below
        // and the write to the shared cache slot. Invocations resolve in
        // whatever order git finishes; without this the slower one's result
        // lands last, and the tab shows — or reloads from disk — the older diff.
        let coordinator = branchChangesCoordinator
        let ticket = coordinator.begin(paneID: paneID, originatingDocumentID: originatingDocumentID)
        let opener = BranchChangesOpener()

        let task = Task { @MainActor in
            let render = BranchRender(
                paneID: paneID, originatingDocumentID: originatingDocumentID, ticket: ticket,
                automatically: automatically, coordinator: coordinator, opener: opener
            )
            var didApply = false
            defer {
                focusIntent?.cancel()
                coordinator.finish(ticket, paneID: paneID)
                completion(didApply)
            }
            if !automatically {
                TerminalAccessibilityAnnouncer.announce(
                    String(
                        localized: "Reading branch changes.",
                        comment: "VoiceOver announcement when rendering a pane's branch diff starts"
                    )
                )
            }
            let result = await opener.open(
                session: session,
                pane: pane,
                comparison: comparison,
                expectedAutomaticCacheURL: expectedAutomaticCacheURL,
                claimingSlot: { coordinator.claimSlot($0, ticket: ticket) }
            )
            didApply = applyBranchRender(
                result, render: render, reportFailure: reportFailure,
                requestFocus: { tabID, sessionID in
                    guard let intent = focusIntent else { return }
                    if documentTabActions.requestFocus(for: tabID, in: sessionID, intent: intent) {
                        focusIntent = nil
                    }
                }
            )
        }
        coordinator.attach(task, ticket: ticket, paneID: paneID)
    }

    private func branchChangesTarget(
        paneID: TerminalPane.ID, automatically: Bool, reportFailure: @MainActor (BranchChangesFailure) -> Void
    ) -> (TerminalSession, TerminalPane)? {
        guard let sessionID = sessionStore.sessionIDContainingPane(paneID),
            let session = sessionStore.session(id: sessionID),
            let pane = session.layout.pane(id: paneID)
        else {
            return nil
        }
        // The remote gate runs HERE, on the main actor, before any work is
        // spawned. The opener re-asserts it, but a remote pane must not cost a
        // detached task and a path-bar filesystem walk to be told no.
        guard case .local = pane.executionPlan, pane.remotePresentationHost == nil else {
            reportFailure(.remotePane)
            if !automatically { showBranchChangesFailureAlert(.remotePane) }
            return nil
        }
        if automatically, branchChangesCoordinator.refreshingPaneIDs.contains(paneID) {
            return nil
        }
        return (session, pane)
    }

    private struct BranchRender {
        let paneID: TerminalPane.ID
        let originatingDocumentID: DocumentPane.ID?
        let ticket: Int
        let automatically: Bool
        let coordinator: BranchChangesCoordinator
        let opener: BranchChangesOpener
    }

    private func applyBranchRender(
        _ result: Result<OpenedBranchChanges, BranchChangesFailure>, render: BranchRender,
        reportFailure: @MainActor (BranchChangesFailure) -> Void,
        requestFocus: @escaping (DocumentPane.ID, TerminalSession.ID) -> Void
    ) -> Bool {
        let ticket = render.ticket
        let coordinator = render.coordinator
        let opener = render.opener
        let automatically = render.automatically
        var didApply = false
        guard !Task.isCancelled else {
            BranchChangesCompletion.finalizeWrite(
                result,
                ticket: ticket,
                coordinator: coordinator,
                completeWrite: { opener.completeWrite(at: $0) }
            )
            SessionPersistence.scheduleGeneratedDocumentPrune(keeping: sessionStore)
            return false
        }

        BranchChangesCompletion.apply(
            result,
            paneID: render.paneID,
            originatingDocumentID: render.originatingDocumentID,
            ticket: ticket,
            store: sessionStore,
            coordinator: coordinator,
            completeWrite: { opener.completeWrite(at: $0) },
            alert: { failure in
                reportFailure(failure)
                if !automatically { showBranchChangesFailureAlert(failure) }
            },
            comparisonDidChange: showBranchChangesComparisonChangedNotice,
            refreshWasSuperseded: showBranchChangesRefreshSupersededNotice,
            requestFocus: requestFocus,
            didApply: { didApply = true },
            announce: !automatically
        )
        SessionPersistence.scheduleGeneratedDocumentPrune(keeping: sessionStore)
        return didApply
    }

    private func showBranchChangesComparisonChangedNotice(_ identity: BranchChangesIdentity) {
        let toastID = UUID()
        quickRunToast = QuickRunToast(
            id: toastID,
            command: identity.displayRepositoryName,
            output: String(
                localized: "\(identity.displayBranch) compared with \(identity.displayBaseRef).",
                comment:
                    "Notice text after refreshing a branch changes tab when its branch, base, or repository comparison changed"
            ),
            state: .notice(
                kicker: String(
                    localized: "Comparison changed",
                    comment:
                        "Notice heading after refreshing a branch changes tab when its branch, base, or repository comparison changed"
                )
            )
        )
        scheduleQuickRunToastDismissal(id: toastID)
    }

    private func showBranchChangesRefreshSupersededNotice(_ identity: BranchChangesIdentity) {
        let toastID = UUID()
        quickRunToast = QuickRunToast(
            id: toastID,
            command: identity.displayRepositoryName,
            output: String(
                localized: "Changes for \(identity.displayBranch) opened in another tab.",
                comment:
                    "Notice text when Show Branch Changes cancels a tab's in-flight Refresh and opens its newer comparison in a different tab"
            ),
            state: .notice(
                kicker: String(
                    localized: "Refresh canceled",
                    comment:
                        "Notice heading when Show Branch Changes cancels a tab's in-flight Refresh and opens its newer comparison in a different tab"
                )
            )
        )
        scheduleQuickRunToastDismissal(id: toastID)
    }

    private func showBranchChangesFailureAlert(_ failure: BranchChangesFailure) {
        AppDialog.notice(
            String(
                localized: "Can't Show Branch Changes",
                comment: "Alert title shown when awesoMux cannot open a pane's branch diff."),
            BranchChangesOpener.failureDescription(for: failure))
    }
}
