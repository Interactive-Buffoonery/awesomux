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
        guard let sessionID = sessionStore.sessionIDContainingPane(paneID),
            let session = sessionStore.session(id: sessionID),
            let pane = session.layout.pane(id: paneID)
        else {
            completion(false)
            return
        }
        // The remote gate runs HERE, on the main actor, before any work is
        // spawned. The opener re-asserts it, but a remote pane must not cost a
        // detached task and a path-bar filesystem walk to be told no.
        guard case .local = pane.executionPlan, pane.remotePresentationHost == nil else {
            reportFailure(.remotePane)
            if !automatically { showBranchChangesFailureAlert(.remotePane) }
            completion(false)
            return
        }
        if automatically, branchChangesCoordinator.refreshingPaneIDs.contains(paneID) {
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
            guard !Task.isCancelled else {
                BranchChangesCompletion.finalizeWrite(
                    result,
                    ticket: ticket,
                    coordinator: coordinator,
                    completeWrite: { opener.completeWrite(at: $0) }
                )
                SessionPersistence.scheduleGeneratedDocumentPrune(keeping: sessionStore)
                return
            }

            BranchChangesCompletion.apply(
                result,
                paneID: paneID,
                originatingDocumentID: originatingDocumentID,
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
                requestFocus: { tabID, sessionID in
                    guard let intent = focusIntent else { return }
                    if documentTabActions.requestFocus(
                        for: tabID,
                        in: sessionID,
                        intent: intent
                    ) {
                        focusIntent = nil
                    }
                },
                didApply: { didApply = true },
                announce: !automatically
            )
            SessionPersistence.scheduleGeneratedDocumentPrune(keeping: sessionStore)
        }
        coordinator.attach(task, ticket: ticket, paneID: paneID)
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
}

extension AwesoMuxApp {
    func openGitHubIssueForActivePane() {
        healSheetWedgeBeforeGatedCommand()
        guard !isAnySheetPresented, let session = sessionStore.selectedSession, let pane = session.activePane else { return }
        appDelegate.surfacePrimaryWindowIfNotVisible()
        Task { @MainActor in
            var initialValue: String?
            var detail = String(
                localized: "Enter a GitHub issue URL or a number when the current repository has one target.",
                comment: "Explains which targets the GitHub issue opener accepts"
            )
            while case .selection(let input) = await PullRequestSelectionPrompt.choose(
                detail: detail, initialValue: initialValue, mode: .issue
            ) {
                guard let current = sessionStore.selectedSession, current.id == session.id,
                    let active = current.activePane, active.id == pane.id
                else { return }
                let identity = await IssueDocumentOpener.resolve(input, session: current, pane: active)
                guard sessionStore.selectedSessionID == session.id,
                    let live = sessionStore.selectedSession?.activePane, live.id == active.id,
                    live.terminalSessionID == active.terminalSessionID, live.workingDirectory == active.workingDirectory,
                    live.executionPlan == active.executionPlan,
                    live.remotePresentationHost == active.remotePresentationHost
                else { return }
                if let identity {
                    sessionStore.openIssuePane(identity, in: session.id, associatedWith: pane.id)
                    return
                }
                detail = String(
                    localized: "Enter a valid GitHub issue URL. A number requires one target repository in the current terminal.",
                    comment: "The provided issue URL or number could not be resolved"
                )
                initialValue = input
            }
        }
    }

    func openPullRequestForActivePane(
        lookupDirectory: String? = nil,
        pinned: PullRequestBadgeOpenRequest? = nil,
        selection: String? = nil
    ) {
        healSheetWedgeBeforeGatedCommand()
        guard !isAnySheetPresented, let session = sessionStore.selectedSession,
            let pane = session.layout.pane(id: session.activePaneID),
            pinned.map({ $0.sessionID == session.id && $0.paneID == pane.id }) ?? true
        else { return }
        appDelegate.surfacePrimaryWindowIfNotVisible()
        let ticket = UUID()
        pullRequestDocumentTask?.cancel()
        pullRequestDocumentGeneration = ticket
        TerminalAccessibilityAnnouncer.announce(String(localized: "Opening pull request."))
        pullRequestDocumentTask = Task { @MainActor in
            defer {
                if pullRequestDocumentGeneration == ticket {
                    pullRequestDocumentGeneration = nil
                    pullRequestDocumentTask = nil
                }
            }
            let stillCurrent: @MainActor @Sendable () -> Bool = {
                guard !Task.isCancelled, self.pullRequestDocumentGeneration == ticket,
                    self.sessionStore.selectedSessionID == session.id,
                    let liveSession = self.sessionStore.session(id: session.id),
                    liveSession.activePaneID == pane.id,
                    let livePane = liveSession.layout.pane(id: pane.id),
                    livePane.executionPlan == pane.executionPlan,
                    livePane.remotePresentationHost == pane.remotePresentationHost,
                    livePane.workingDirectory == pane.workingDirectory,
                    liveSession.workingDirectory == session.workingDirectory,
                    livePane.terminalSessionID == pane.terminalSessionID
                else { return false }
                return true
            }
            if pane.executionPlan != .local || pane.remotePresentationHost != nil {
                await promptForRemotePullRequest(session: session, pane: pane, stillCurrent: stillCurrent)
                return
            }
            if pinned == nil, selection == nil, lookupDirectory == nil,
                pane.executionPlan == .local, pane.remotePresentationHost == nil,
                await choosePullRequestWorktree(session: session, pane: pane, stillCurrent: stillCurrent, onlyIfMultiple: true)
            {
                return
            }
            do {
                let identity = try await PullRequestDocumentOpener().open(
                    session: session, pane: pane, lookupDirectory: lookupDirectory,
                    pinned: pinned, selection: selection, ifStillCurrent: stillCurrent
                )
                guard stillCurrent(),
                    sessionStore.openPullRequestPane(identity, in: session.id, associatedWith: pane.id) != nil
                else { return }
                TerminalAccessibilityAnnouncer.announce(String(localized: "Pull request opened."))
            } catch {
                guard stillCurrent() else { return }
                await handlePullRequestFailure(
                    error, session: session, pane: pane, request: (lookupDirectory, selection), stillCurrent: stillCurrent)
            }
        }
    }

    private func promptForRemotePullRequest(
        session: TerminalSession, pane: TerminalPane, stillCurrent: @MainActor @Sendable () -> Bool
    ) async {
        var value = TerminalPRLinks.shared.candidate(session: session, pane: pane)?.absoluteString
        var detail = String(localized: "Paste a pull request URL. This Mac uses your Source Control connection to open it.")
        while stillCurrent() {
            guard
                case .selection(let input) = await PullRequestSelectionPrompt.choose(
                    detail: detail, initialValue: value, mode: .remote),
                stillCurrent()
            else { return }
            value = input.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: value ?? ""), TerminalPRLink(recognizing: url) != nil {
                await TerminalPRLinks.shared.route(
                    url, sessionID: session.id, paneID: pane.id, store: sessionStore, destination: .app)
                return
            }
            detail = String(
                localized: "Enter a full HTTPS pull request URL ending in /pull/123.",
                comment: "Invalid pull request URL. Keep the example path literal.")
        }
    }

    private func handlePullRequestFailure(
        _ error: Error, session: TerminalSession, pane: TerminalPane,
        request: (lookupDirectory: String?, selection: String?),
        stillCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async {
        let title = String(localized: "Can’t Open Pull Request")
        switch (error as? PullRequestDocumentFailure, error as? ForgeError, error as? ForgeDiscoveryError) {
        case (.noMatchingPullRequest, _, _), (.ambiguousPullRequest, _, _), (.invalidSelection, _, _):
            await retryPullRequestSelection(error, session: session, pane: pane, request: request, stillCurrent: stillCurrent)
        case (.connectionRequired, _, _), (_, .authenticationRequired, _), (_, .accountMismatch, _):
            AppDialog.notice(
                title, PullRequestDocumentFailure.connectionRequired.localizedDescription,
                actionTitle: String(localized: "Source Control Settings")
            ) { openSettingsWindow(section: .sourceControl) }
        case (_, .profileChanged, _), (_, _, .sourceChanged):
            AppDialog.notice(title, PullRequestDocumentFailure.sourceChanged.localizedDescription)
        case (_, _, .noRemote):
            AppDialog.notice(
                title, String(localized: "No Git remote is available for this branch."),
                actionTitle: String(localized: "Source Control Settings")
            ) { openSettingsWindow(section: .sourceControl) }
        case (_, .offline, _):
            AppDialog.notice(title, String(localized: "The provider is unreachable. Check the network and try again."))
        case (_, .paused(_, let until), _):
            let detail =
                until.map { String(localized: "The connection is paused until \($0.formatted()).") }
                ?? String(localized: "The connection is temporarily paused.")
            AppDialog.notice(title, detail)
        case (let failure?, _, _):
            AppDialog.notice(title, failure.localizedDescription)
        default:
            if let failure = error as? SourceControlProfileError {
                AppDialog.notice(title, failure.localizedDescription, actionTitle: String(localized: "Source Control Settings")) {
                    openSettingsWindow(section: .sourceControl)
                }
            } else {
                AppDialog.notice(title, String(localized: "The provider could not open a pull request for this branch."))
            }
        }
    }

    private func retryPullRequestSelection(
        _ error: Error, session: TerminalSession, pane: TerminalPane,
        request: (lookupDirectory: String?, selection: String?),
        stillCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async {
        let (lookupDirectory, selection) = request
        let choice = await PullRequestSelectionPrompt.choose(detail: error.localizedDescription, initialValue: selection)
        guard stillCurrent() else { return }
        switch choice {
        case .selection(let value):
            openPullRequestForActivePane(lookupDirectory: lookupDirectory, selection: value)
        case .worktree:
            _ = await choosePullRequestWorktree(session: session, pane: pane, stillCurrent: stillCurrent)
        case nil:
            break
        }
    }

    private func choosePullRequestWorktree(
        session: TerminalSession, pane: TerminalPane,
        stillCurrent: @escaping @MainActor @Sendable () -> Bool,
        onlyIfMultiple: Bool = false
    ) async -> Bool {
        let records: [GitWorktreeRecord]? = await Task.detached {
            let model = TerminalPathBarModel.make(pane: pane, session: session)
            guard let root = model.validatedRepoRootPath,
                case .located(let context) = await LocalGitRepositoryLocator().locate(startingAt: URL(fileURLWithPath: root)),
                case .success(let parsed) = await GitWorktreeService().list(in: context)
            else { return nil }
            return parsed.records.filter { !$0.isBare && !$0.isDetached && $0.prunableReason == nil }
        }.value
        guard stillCurrent(), sessionStore.selectedSessionID == session.id,
            sessionStore.session(id: session.id)?.activePaneID == pane.id
        else { return true }
        if onlyIfMultiple, (records?.count ?? 0) <= 1 { return false }
        let title = String(localized: "Open Pull Request from Worktree")
        guard let records, !records.isEmpty else {
            AppDialog.notice(title, String(localized: "Could not find available worktrees for this shell's repository."))
            return true
        }
        guard
            let index = await AppDialog.choose(
                title: title, detail: String(localized: "Choose the checkout to query. The terminal directory stays unchanged."),
                rows: records.map { DialogChoice(name: $0.displayBranch, detail: $0.canonicalPath.path) },
                action: String(localized: "Open Pull Request")
            ), records.indices.contains(index), stillCurrent(), sessionStore.selectedSessionID == session.id,
            sessionStore.session(id: session.id)?.activePaneID == pane.id
        else { return true }
        openPullRequestForActivePane(lookupDirectory: records[index].canonicalPath.path)
        return true
    }

    private func showBranchChangesFailureAlert(_ failure: BranchChangesFailure) {
        AppDialog.notice(
            String(
                localized: "Can't Show Branch Changes",
                comment: "Alert title shown when awesoMux cannot open a pane's branch diff."),
            BranchChangesOpener.failureDescription(for: failure))
    }
}
