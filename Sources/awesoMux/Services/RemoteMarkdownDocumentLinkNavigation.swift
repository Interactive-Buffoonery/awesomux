import AwesoMuxCore
import Foundation

/// Opens a Markdown→Markdown link from a remote snapshot tab as another remote
/// snapshot, reusing the declared `ResourceIdentity` location (never the title
/// host or local cache path).
enum RemoteMarkdownDocumentLinkNavigation {
    /// Pure reference construction for tests and the click sink. Fail closed on
    /// missing identity support, paths outside the source document directory,
    /// or URLs that are not remote-resolved document links.
    static func reference(
        forOpenedLinkURL url: URL,
        from source: ResourceIdentity
    ) -> RemoteMarkdownReference? {
        RemoteMarkdownReference.make(openedLinkURL: url, relativeTo: source)
    }

    /// Interactive Md→Md open. Mirrors OSC remote-open a11y: first-waiter
    /// loading speech and first-waiter outcome via
    /// `RemoteMarkdownTabRefresh.apply(announceOutcome:)`. Routing failures keep
    /// the existing alert presenter. Progress chrome is identity-keyed document
    /// overlay on the source pin plus fetch identity — never a provisional
    /// `DocumentPane`.
    ///
    /// A destination that carries a `#fragment` opens at the top. A new tab is
    /// already there; an existing tab asks its document group to reset either
    /// the mounted TextKit viewport or the unmounted tab's saved anchor before
    /// selection. Heading-specific jumps remain deferred.
    @MainActor
    @discardableResult
    static func open(
        url: URL,
        from source: ResourceIdentity,
        sourceDocumentID: DocumentPane.ID? = nil,
        in sessionID: TerminalSession.ID,
        associatedWith paneID: TerminalPane.ID?,
        sessionStore: SessionStore,
        coordinator: RemoteMarkdownDocumentLinkCoordinator? = .shared,
        startAttempt: (@MainActor (RemoteMarkdownReference) -> RemoteMarkdownFetchCoordinator.PreparedAttempt)? = nil,
        fetch: (@MainActor (RemoteMarkdownReference) async -> RemoteMarkdownFetchOutcome?)? = nil,
        onRoutingFailure: @MainActor () -> Void = {
            GhosttyRuntime.remoteMarkdownRoutingFailurePresenter(nil)
        },
        onFetchFailure: @MainActor () -> Void = {
            GhosttyRuntime.remoteMarkdownFetchFailurePresenter(nil)
        },
        onAnnounceLoading: @MainActor () -> Void = {
            TerminalAccessibilityAnnouncer.announceRemoteMarkdownLoading()
        },
        onAnnounceOutcome: @MainActor (RemoteMarkdownFetchOutcome) -> Void = {
            TerminalAccessibilityAnnouncer.announceRemoteMarkdown($0)
        },
        onAnnounceFragmentOpened: @MainActor () -> Void = {
            TerminalAccessibilityAnnouncer.announceRemoteMarkdownOpenedAtTop()
        },
        onScrollFragmentTargetToTop: @MainActor (DocumentPane.ID) -> Bool = { _ in false },
        progress: RemoteMarkdownFetchProgressCoordinator = .shared
    ) async -> DocumentPane.ID? {
        guard let reference = reference(forOpenedLinkURL: url, from: source) else {
            onRoutingFailure()
            return nil
        }
        // Drop a re-click for a file that is already opening: the fetch layer
        // would coalesce the network work, but this second caller would still
        // load-announce, apply, and outcome-announce again.
        if let coordinator, !coordinator.begin(sessionID: sessionID, identity: reference.identity) {
            return nil
        }
        defer { coordinator?.finish(sessionID: sessionID, identity: reference.identity) }
        let navigation = Navigation(
            sessionStore: sessionStore, sessionID: sessionID, paneID: paneID, source: source, reference: reference, url: url)
        guard let read = await navigation.authorize(sourceDocumentID: sourceDocumentID) else { return nil }
        let prepared = navigation.prepare(read, startAttempt: startAttempt, fetch: fetch)
        let origin = RemoteMarkdownFetchProgressCoordinator.Origin.document
        _ = progress.begin(
            sessionID: sessionID,
            identity: reference.identity,
            origin: origin,
            overlayIdentity: source
        )
        let isFirstWaiter = prepared.ownsAnnouncements
        if isFirstWaiter {
            onAnnounceLoading()
        }
        defer {
            progress.finish(
                sessionID: sessionID,
                identity: reference.identity,
                origin: origin,
                overlayIdentity: source
            )
        }
        let attempt = await RemoteMarkdownReadRouting.wait(for: read) { await prepared.value() }
        guard RemoteMarkdownReadRouting.validate(read, store: sessionStore), !Task.isCancelled else { return nil }
        guard let outcome = attempt.outcome else {
            guard sessionStore.session(id: sessionID) != nil else {
                return nil
            }
            // The sheet is both the sighted failure state and VoiceOver's
            // result cue. A prior live Refresh may already have claimed the
            // result through its visible stale banner and failure announcement.
            if attempt.cohort.claimOutcome(sessionID: sessionID) { onFetchFailure() }
            return nil
        }
        let (openedID, targetAlreadyOpen) = navigation.apply(outcome, read: read)
        let ownsOutcome = openedID != nil && attempt.cohort.claimOutcome(sessionID: sessionID)
        if ownsOutcome { onAnnounceOutcome(outcome) }
        let landedAtTop = navigation.handleFragment(
            outcome, openedID: openedID, targetAlreadyOpen: targetAlreadyOpen,
            onScrollFragmentTargetToTop: onScrollFragmentTargetToTop)
        if ownsOutcome, landedAtTop { onAnnounceFragmentOpened() }
        return openedID
    }

    @MainActor
    private struct Navigation {
        let sessionStore: SessionStore
        let sessionID: TerminalSession.ID
        let paneID: TerminalPane.ID?
        let source: ResourceIdentity
        let reference: RemoteMarkdownReference
        let url: URL

        func authorize(sourceDocumentID: DocumentPane.ID?) async -> RemoteMarkdownReadRouting.Read? {
            let sourceDocument: DocumentPane?
            if let sourceDocumentID {
                sourceDocument = sessionStore.session(id: sessionID)?.layout.firstDocumentGroup?.tab(id: sourceDocumentID)
            } else {
                sourceDocument = sessionStore.session(id: sessionID)?.layout.firstDocumentGroup?.tab(forRemoteResource: source)
            }
            guard let sourceDocument,
                sourceDocument.remoteResourceIdentity == source,
                let captured = RemoteMarkdownReadRouting.origin(
                    sessionID: sessionID, paneID: paneID, documentID: sourceDocument.id, store: sessionStore
                ),
                let read = await RemoteMarkdownReadRouting.authorize(
                    path: reference.remotePath, origin: captured, store: sessionStore, locksPath: true),
                RemoteMarkdownReadRouting.consume(read, store: sessionStore)
            else { return nil }
            return read
        }

        func prepare(
            _ read: RemoteMarkdownReadRouting.Read,
            startAttempt: (@MainActor (RemoteMarkdownReference) -> RemoteMarkdownFetchCoordinator.PreparedAttempt)?,
            fetch: (@MainActor (RemoteMarkdownReference) async -> RemoteMarkdownFetchOutcome?)?
        ) -> RemoteMarkdownFetchCoordinator.PreparedAttempt {
            let prepared: RemoteMarkdownFetchCoordinator.PreparedAttempt
            if let startAttempt {
                prepared = startAttempt(reference)
            } else if let fetch {
                let cohort = RemoteMarkdownFetchCoordinator.Cohort()
                cohort.add(.document)
                prepared = .init(
                    cohort: cohort,
                    ownsAnnouncements: true,
                    task: Task { await fetch(reference) },
                    isNew: true,
                    onCoalesced: nil,
                    onRegistered: nil
                )
            } else {
                prepared = read.fetcher(store: sessionStore).startAttempt(
                    reference,
                    consumer: .document,
                    announcementSessionID: sessionID
                )
            }
            return prepared
        }

        func handleFragment(
            _ outcome: RemoteMarkdownFetchOutcome, openedID: DocumentPane.ID?, targetAlreadyOpen: Bool,
            onScrollFragmentTargetToTop: @MainActor (DocumentPane.ID) -> Bool
        ) -> Bool {
            // Stale cache and failure pages contradict the cue; a session gone
            // mid-fetch returns nil from apply. Existing tabs must confirm that
            // their mounted viewport or saved unmounted anchor was reset first.
            if let openedID,
                case .fresh = outcome,
                let fragment = url.fragment,
                !fragment.isEmpty
            {
                let landedAtTop =
                    !targetAlreadyOpen || onScrollFragmentTargetToTop(openedID)
                return landedAtTop
            }
            return false
        }

        func apply(_ outcome: RemoteMarkdownFetchOutcome, read: RemoteMarkdownReadRouting.Read) -> (
            openedID: DocumentPane.ID?, targetAlreadyOpen: Bool
        ) {
            // Checked after the fetch so a tab opened or closed elsewhere during
            // the SSH round trip is not judged against a stale snapshot.
            let targetAlreadyOpen =
                sessionStore.session(id: sessionID)?.layout.firstDocumentGroup?
                .tab(forRemoteResource: reference.identity) != nil
            let openedID = RemoteMarkdownTabRefresh.apply(
                outcome,
                in: sessionID,
                associatedWith: paneID,
                sessionStore: sessionStore,
                readPolicy: read.attempt.readPolicy,
                selectingTab: true,
                announceOutcome: false
            )
            return (openedID, targetAlreadyOpen)
        }
    }
}
