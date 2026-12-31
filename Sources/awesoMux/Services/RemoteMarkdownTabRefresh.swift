import AwesoMuxCore
import SwiftUI

/// Shared apply path for remote Markdown fetch outcomes.
///
/// Live link opens, restore re-fetch, and the document-tab Refresh button all
/// funnel here so they cannot drift: record through
/// `RemoteSnapshotStalePolicy`, then open/update the document tab the same way
/// the live path always has.
enum RemoteMarkdownTabRefresh {
    static func fetchConsumer(
        announcesOutcome: Bool
    ) -> RemoteMarkdownFetchCoordinator.Cohort.Consumer {
        announcesOutcome ? .refresh : .restore
    }

    struct RestoreTarget: Equatable, Sendable {
        let sessionID: TerminalSession.ID
        let documentID: DocumentPane.ID
        let identity: ResourceIdentity
        let associatedTerminalPaneID: TerminalPane.ID?
    }

    /// Records the outcome, then opens or updates the matching document tab.
    ///
    /// - Parameter selectingTab: Live opens and footer Refresh pass `true`
    ///   (subject to the compose guard inside `openDocumentPane`) and heal a
    ///   dead terminal association so send/stage is not stuck disabled. Restore
    ///   re-fetch passes `false` so a late SSH round-trip cannot steal selection
    ///   or capture whichever pane is active at launch.
    /// - Parameter announceOutcome: When true (footer Refresh), speak the
    ///   fetch result. Restore leaves this false so relaunch does not narrate
    ///   every remote tab.
    /// - Returns: The document tab id that received the snapshot, when open
    ///   succeeded — used by Md→Md navigation to request focus.
    @MainActor
    @discardableResult
    static func apply(
        _ outcome: RemoteMarkdownFetchOutcome,
        in sessionID: TerminalSession.ID,
        associatedWith paneID: TerminalPane.ID?,
        sessionStore: SessionStore,
        readPolicy: RemoteDocumentReadPolicy = .declaredIdentity,
        selectingTab: Bool,
        announceOutcome: Bool = false
    ) -> DocumentPane.ID? {
        // Before opening: `DocumentPaneView` seeds its banner state at init, so
        // a note recorded afterwards would not be seen until the next remount.
        // The same order matters for an in-place refresh whose fileURL does not
        // change — the notification must land while the view is already up.
        RemoteSnapshotStalePolicy.record(outcome)
        let snapshot = outcome.snapshot
        let openedID = sessionStore.openDocumentPane(
            fileURL: snapshot.fileURL,
            in: sessionID,
            associatedWith: paneID,
            remoteResourceIdentity: snapshot.identity,
            remoteReadPolicy: readPolicy,
            // Footer Refresh / live open: heal a dead (restored-nil)
            // association. Restore re-fetch keeps `.preserveNil` so a
            // background tab cannot capture the launch-time active pane.
            associationPolicy: selectingTab ? .captureActivePaneWhenNil : .preserveNil,
            // `true` means "prefer select" — leave the compose-guard default
            // inside `openDocumentPane`. `false` is an explicit never-select
            // for restore re-fetch of background tabs.
            selectingNewTab: selectingTab ? nil : false
        )
        // Speak the outcome only when a tab actually opened. A session torn
        // down mid-fetch returns nil, and a success cue with nothing on screen
        // misleads VoiceOver.
        if announceOutcome, openedID != nil {
            TerminalAccessibilityAnnouncer.announceRemoteMarkdown(outcome)
        }
        return openedID
    }

    /// Fetches one remote snapshot and applies the outcome when the tab is
    /// still present. Returns the outcome for tests; `nil` means the fetch was
    /// refused, the tab disappeared mid-flight, the cache/failure write failed,
    /// or another refresh for this tab is already in flight.
    ///
    /// - Parameter coordinator: When provided, gates concurrent callers for the
    ///   same document id so a send-bar remount cannot start a second announce
    ///   path while the first SSH round trip is still finishing.
    ///
    /// A `nil` fetch still records a refresh-failed policy note against the
    /// tab's current path (the stale banner) and speaks the unavailable outcome
    /// when `announceOutcome` (the send-bar Refresh, which also speaks success)
    /// or `announceFailure` (restore, which speaks only a failure for the tab
    /// the user is looking at) is set. No alert is presented: the banner and
    /// announcement already tell the whole story.
    ///
    /// - Parameter announceFailure: Speaks only the unavailable outcome, not
    ///   success. Restore uses it for the selected tab so a launch-time failure
    ///   over the visible document is announced, while background tabs stay
    ///   silent and a launch-time success is not narrated.
    @MainActor
    @discardableResult
    static func refresh(
        identity: ResourceIdentity,
        documentID: DocumentPane.ID,
        in sessionID: TerminalSession.ID,
        associatedWith paneID: TerminalPane.ID?,
        sessionStore: SessionStore,
        selectingTab: Bool = false,
        announceOutcome: Bool = false,
        announceFailure: Bool = false,
        coordinator: RemoteMarkdownRefreshCoordinator? = nil,
        progress: RemoteMarkdownFetchProgressCoordinator = .shared,
        onAnnounceLoading: @MainActor () -> Void = {
            TerminalAccessibilityAnnouncer.announceRemoteMarkdownLoading()
        },
        onAnnounceOutcome: @MainActor (RemoteMarkdownFetchOutcome) -> Void = {
            TerminalAccessibilityAnnouncer.announceRemoteMarkdown($0)
        },
        onAnnounceFailure: @MainActor () -> Void = {
            TerminalAccessibilityAnnouncer.announceRemoteMarkdownRefreshUnavailable()
        },
        startAttempt: (@MainActor (RemoteMarkdownReference) -> RemoteMarkdownFetchCoordinator.PreparedAttempt)? = nil,
        fetch: (@MainActor (RemoteMarkdownReference) async -> RemoteMarkdownFetchOutcome?)? = nil
    ) async -> RemoteMarkdownFetchOutcome? {
        // A cancelled sweep must neither claim the coordinator latch nor
        // record a failure it never attempted.
        guard !Task.isCancelled else { return nil }
        if let coordinator, !coordinator.begin(documentID: documentID) {
            return nil
        }
        defer { coordinator?.finish(documentID: documentID) }

        guard let reference = RemoteMarkdownReference.make(identity: identity) else {
            return nil
        }
        let refresh = Refresh(
            identity: identity, documentID: documentID, sessionID: sessionID, paneID: paneID, sessionStore: sessionStore,
            selectingTab: selectingTab, announceOutcome: announceOutcome, announceFailure: announceFailure)
        guard let read = await refresh.authorize(reference) else { return nil }
        let prepared = refresh.prepare(reference, read: read, startAttempt: startAttempt, fetch: fetch)
        refresh.begin(prepared, progress: progress, onAnnounceLoading: onAnnounceLoading)
        defer { refresh.finish(progress: progress) }
        let attempt = await RemoteMarkdownReadRouting.wait(for: read) { await prepared.value() }
        return refresh.complete(attempt, read: read, onAnnounceOutcome: onAnnounceOutcome, onAnnounceFailure: onAnnounceFailure)
    }

    @MainActor
    private struct Refresh {
        let identity: ResourceIdentity
        let documentID: DocumentPane.ID
        let sessionID: TerminalSession.ID
        let paneID: TerminalPane.ID?
        let sessionStore: SessionStore
        let selectingTab: Bool
        let announceOutcome: Bool
        let announceFailure: Bool

        func authorize(_ reference: RemoteMarkdownReference) async -> RemoteMarkdownReadRouting.Read? {
            guard
                sessionStore.session(id: sessionID)?.layout.firstDocumentGroup?
                    .tab(id: documentID) != nil
            else {
                return nil
            }
            let livePaneID = paneID.flatMap { sessionStore.session(id: sessionID)?.layout.pane(id: $0)?.id }
            guard
                let captured = RemoteMarkdownReadRouting.origin(
                    sessionID: sessionID, paneID: livePaneID, documentID: documentID, store: sessionStore
                )
            else { return nil }
            guard captured.documentIdentity == identity else { return nil }
            // Background restore cannot ask for a new one-operation confirmation.
            if !selectingTab, captured.documentReadPolicy == .confirmationRequired { return nil }
            guard
                let read = await RemoteMarkdownReadRouting.authorize(
                    path: reference.remotePath, origin: captured, store: sessionStore, locksPath: true
                ), !Task.isCancelled, RemoteMarkdownReadRouting.consume(read, store: sessionStore)
            else { return nil }
            return read
        }

        func prepare(
            _ reference: RemoteMarkdownReference, read: RemoteMarkdownReadRouting.Read,
            startAttempt: (@MainActor (RemoteMarkdownReference) -> RemoteMarkdownFetchCoordinator.PreparedAttempt)? = nil,
            fetch: (@MainActor (RemoteMarkdownReference) async -> RemoteMarkdownFetchOutcome?)? = nil
        ) -> RemoteMarkdownFetchCoordinator.PreparedAttempt {
            // Footer Refresh shares announcement ownership with link opens for the
            // same remote file. Keep the tab latch above as the stronger duplicate
            // guard for repeated Refresh clicks; this identity-keyed claim only
            // decides which otherwise-valid caller speaks.
            let consumer = RemoteMarkdownTabRefresh.fetchConsumer(announcesOutcome: announceOutcome)
            let prepared: RemoteMarkdownFetchCoordinator.PreparedAttempt
            if let startAttempt {
                prepared = startAttempt(reference)
            } else if let fetch {
                let cohort = RemoteMarkdownFetchCoordinator.Cohort()
                cohort.add(consumer)
                prepared = .init(
                    cohort: cohort,
                    ownsAnnouncements: consumer != .restore,
                    task: Task { await fetch(reference) },
                    isNew: true,
                    onCoalesced: nil,
                    onRegistered: nil
                )
            } else {
                prepared = read.fetcher(store: sessionStore).startAttempt(
                    reference,
                    consumer: consumer,
                    announcementSessionID: sessionID
                )
            }
            return prepared
        }

        func begin(
            _ prepared: RemoteMarkdownFetchCoordinator.PreparedAttempt, progress: RemoteMarkdownFetchProgressCoordinator,
            onAnnounceLoading: @MainActor () -> Void
        ) {
            let participatesInAnnouncementOwnership = announceOutcome || announceFailure
            if participatesInAnnouncementOwnership {
                _ = progress.begin(
                    sessionID: sessionID,
                    identity: identity,
                    origin: announceOutcome ? .refresh : .restore
                )
                let ownsAnnouncements = prepared.ownsAnnouncements
                if announceOutcome, ownsAnnouncements {
                    onAnnounceLoading()
                }
            }
        }

        func finish(progress: RemoteMarkdownFetchProgressCoordinator) {
            if announceOutcome || announceFailure {
                progress.finish(
                    sessionID: sessionID,
                    identity: identity,
                    origin: announceOutcome ? .refresh : .restore
                )
            }
        }

        func complete(
            _ attempt: RemoteMarkdownFetchCoordinator.Attempt, read: RemoteMarkdownReadRouting.Read,
            onAnnounceOutcome: @MainActor (RemoteMarkdownFetchOutcome) -> Void, onAnnounceFailure: @MainActor () -> Void
        ) -> RemoteMarkdownFetchOutcome? {
            let fetchedOutcome = attempt.outcome
            guard RemoteMarkdownReadRouting.validate(read, store: sessionStore) else { return nil }
            guard !Task.isCancelled else { return nil }
            guard let outcome = fetchedOutcome else {
                noteFailure(attempt, onAnnounceFailure: onAnnounceFailure)
                return nil
            }
            // A closed tab must not be resurrected by a late fetch — same contract
            // as branch-changes Refresh carrying its originating document id.
            guard let liveSession = sessionStore.session(id: sessionID) else {
                return nil
            }
            guard liveSession.layout.firstDocumentGroup?.tab(id: documentID) != nil else { return nil }
            let openedID = RemoteMarkdownTabRefresh.apply(
                outcome,
                in: sessionID,
                associatedWith: paneID,
                sessionStore: sessionStore,
                readPolicy: read.attempt.readPolicy,
                selectingTab: selectingTab,
                announceOutcome: false
            )
            if announceOutcome, openedID != nil, attempt.cohort.claimOutcome(sessionID: sessionID) {
                onAnnounceOutcome(outcome)
            }
            return outcome
        }

        func noteFailure(_ attempt: RemoteMarkdownFetchCoordinator.Attempt, onAnnounceFailure: @MainActor () -> Void) {
            let ownsFailureAnnouncement =
                announceFailure
                ? !attempt.hasInteractiveConsumer
                : true
            // A nil outcome is a failed attempt (typically a cache/failure-page
            // write miss), not success. Note the policy against the tab's
            // current path so the stale banner can say so, and speak it for the
            // send-bar Refresh. No alert: the banner and announcement cover it.
            guard
                let tab = sessionStore.session(id: sessionID)?.layout.firstDocumentGroup?
                    .tab(id: documentID)
            else {
                return
            }
            let path = tab.fileURL.standardizedFileURL.path
            // A tab already on the app-generated failure page has no "last
            // copy that arrived" to describe, so neither the banner nor the
            // cached-failure sentence is true for it. Stay silent; the page
            // itself already explains the state.
            if !RemoteMarkdownSnapshotFetcher.isFailureDocumentPath(tab.fileURL) {
                RemoteSnapshotStalePolicy.note(.remoteRefreshFailed, path: path)
                if ownsFailureAnnouncement,
                    announceOutcome || announceFailure,
                    announceOutcome || !attempt.hasFailurePresenter,
                    attempt.cohort.claimOutcome(sessionID: sessionID)
                {
                    onAnnounceFailure()
                }
            }
        }
    }
}

/// The app's remote Markdown Refresh command, addressed by session + document
/// tab so the send bar can refresh the tab it is drawn on.
///
/// Delivered through the environment for the same reason as
/// `BranchChangesRefreshAction`: the fetch needs the session store, and the
/// send bar should not hold a global to reach it.
struct RemoteMarkdownRefreshAction {
    let run:
        @MainActor (
            _ sessionID: TerminalSession.ID,
            _ documentID: DocumentPane.ID,
            _ completion: @escaping @MainActor () -> Void
        ) -> Void
}

extension EnvironmentValues {
    @Entry var remoteMarkdownRefresh: RemoteMarkdownRefreshAction?
}
