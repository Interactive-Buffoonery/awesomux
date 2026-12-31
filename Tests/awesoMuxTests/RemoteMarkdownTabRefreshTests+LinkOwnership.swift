import AwesoMuxCore
import AwesoMuxTestSupport
import Dispatch
import Foundation
import Testing

@testable import awesoMux

extension RemoteMarkdownTabRefreshTests {
    @MainActor
    struct LinkRace {
        let identity: ResourceIdentity
        let source: ResourceIdentity
        let link: URL
        let cacheURL: URL
        let store: SessionStore
        let sessionID: TerminalSession.ID
        let tabID: DocumentPane.ID
        let progress = RemoteMarkdownFetchProgressCoordinator()
        let gate = FetchGate()
        let cohort = RemoteMarkdownFetchCoordinator.Cohort()

        func freshAttempt(
            _ consumer: RemoteMarkdownFetchCoordinator.Cohort.Consumer,
            for reference: RemoteMarkdownReference, waiting: Bool = false
        ) -> RemoteMarkdownFetchCoordinator.PreparedAttempt {
            if waiting {
                return preparedAttempt(consumer: consumer, cohort: cohort) { [gate, cacheURL] in
                    await gate.wait()
                    return .fresh(RemoteMarkdownSnapshot(fileURL: cacheURL, identity: reference.identity))
                }
            }
            return preparedAttempt(
                consumer: consumer,
                outcome: .fresh(RemoteMarkdownSnapshot(fileURL: cacheURL, identity: reference.identity)),
                cohort: cohort
            )
        }
    }

    func linkRace(
        cachePrefix: String, destination: String = "doc.md",
        consumers: [RemoteMarkdownFetchCoordinator.Cohort.Consumer] = [.refresh, .document]
    ) throws -> LinkRace {
        let identity = remoteIdentity()
        let source = remoteIdentity(path: "/repo/README.md")
        let link = try #require(
            RemoteMarkdownReference.linkURL(forMarkdownDestination: destination, relativeTo: source)
        )
        let cacheURL = URL(fileURLWithPath: "/tmp/awesomux-\(cachePrefix)-\(UUID().uuidString).md")
        let setup = try storeWithRemoteTab(identity: identity, cacheURL: cacheURL)
        let store = setup.store
        let sessionID = setup.sessionID
        let tabID = setup.tabID
        _ = try #require(
            store.openDocumentPane(
                fileURL: cacheURL, in: sessionID, remoteResourceIdentity: source,
                associationPolicy: .preserveNil, selectingNewTab: false
            ))
        let race = LinkRace(
            identity: identity, source: source, link: link, cacheURL: cacheURL,
            store: store, sessionID: sessionID, tabID: tabID)
        for consumer in consumers { race.cohort.add(consumer) }
        return race
    }

    func checkRefreshThenLinkSharesAnnouncementOwnership() async throws {
        let race = try linkRace(cachePrefix: "refresh-race", destination: "doc.md#section")
        var refreshLoading = 0
        var refreshOutcomes = 0
        var linkLoading = 0
        var linkOutcomes = 0
        var linkFragmentCues = 0

        let refresh = Task { @MainActor in
            await RemoteMarkdownTabRefresh.refresh(
                identity: race.identity,
                documentID: race.tabID,
                in: race.sessionID,
                associatedWith: nil,
                sessionStore: race.store,
                selectingTab: true,
                announceOutcome: true,
                coordinator: RemoteMarkdownRefreshCoordinator(),
                progress: race.progress,
                onAnnounceLoading: { refreshLoading += 1 },
                onAnnounceOutcome: { _ in refreshOutcomes += 1 },
                startAttempt: { race.freshAttempt(.refresh, for: $0, waiting: true) }
            )
        }
        await race.gate.waitUntilStarted()

        _ = await RemoteMarkdownDocumentLinkNavigation.open(
            url: race.link,
            from: race.source,
            in: race.sessionID,
            associatedWith: nil,
            sessionStore: race.store,
            coordinator: RemoteMarkdownDocumentLinkCoordinator(),
            startAttempt: { race.freshAttempt(.document, for: $0) },
            onAnnounceLoading: { linkLoading += 1 },
            onAnnounceOutcome: { _ in linkOutcomes += 1 },
            onAnnounceFragmentOpened: { linkFragmentCues += 1 },
            progress: race.progress
        )
        race.gate.open()
        _ = await refresh.value

        #expect(refreshLoading == 1)
        #expect(refreshOutcomes == 0)
        #expect(linkLoading == 0)
        #expect(linkOutcomes == 1)
        #expect(linkFragmentCues == 0)
        #expect(!race.progress.isInFlight(sessionID: race.sessionID, identity: race.identity))
    }

    func checkLinkThenRefreshSharesAnnouncementOwnership() async throws {
        let race = try linkRace(cachePrefix: "link-race", consumers: [.document, .refresh])
        var refreshLoading = 0
        var refreshOutcomes = 0
        var linkLoading = 0
        var linkOutcomes = 0

        let open = Task { @MainActor in
            await RemoteMarkdownDocumentLinkNavigation.open(
                url: race.link,
                from: race.source,
                in: race.sessionID,
                associatedWith: nil,
                sessionStore: race.store,
                coordinator: RemoteMarkdownDocumentLinkCoordinator(),
                startAttempt: { race.freshAttempt(.document, for: $0, waiting: true) },
                onAnnounceLoading: { linkLoading += 1 },
                onAnnounceOutcome: { _ in linkOutcomes += 1 },
                progress: race.progress
            )
        }
        await race.gate.waitUntilStarted()

        _ = await RemoteMarkdownTabRefresh.refresh(
            identity: race.identity,
            documentID: race.tabID,
            in: race.sessionID,
            associatedWith: nil,
            sessionStore: race.store,
            selectingTab: true,
            announceOutcome: true,
            coordinator: RemoteMarkdownRefreshCoordinator(),
            progress: race.progress,
            onAnnounceLoading: { refreshLoading += 1 },
            onAnnounceOutcome: { _ in refreshOutcomes += 1 },
            startAttempt: { race.freshAttempt(.refresh, for: $0) }
        )
        race.gate.open()
        _ = await open.value

        #expect(linkLoading == 1)
        #expect(linkOutcomes == 0)
        #expect(refreshLoading == 0)
        #expect(refreshOutcomes == 1)
    }

    func checkRestoreDoesNotTakeSameFileLinkSuccessCues() async throws {
        let race = try linkRace(cachePrefix: "restore-link-success")
        var linkLoading = 0
        var linkOutcomes = 0

        let restore = Task { @MainActor in
            await RemoteMarkdownTabRefresh.refresh(
                identity: race.identity,
                documentID: race.tabID,
                in: race.sessionID,
                associatedWith: nil,
                sessionStore: race.store,
                selectingTab: false,
                announceFailure: true,
                progress: race.progress,
                startAttempt: { race.freshAttempt(.restore, for: $0, waiting: true) }
            )
        }
        await race.gate.waitUntilStarted()
        _ = await RemoteMarkdownDocumentLinkNavigation.open(
            url: race.link,
            from: race.source,
            in: race.sessionID,
            associatedWith: nil,
            sessionStore: race.store,
            coordinator: RemoteMarkdownDocumentLinkCoordinator(),
            startAttempt: { race.freshAttempt(.document, for: $0) },
            onAnnounceLoading: { linkLoading += 1 },
            onAnnounceOutcome: { _ in linkOutcomes += 1 },
            progress: race.progress
        )
        race.gate.open()
        _ = await restore.value

        #expect(linkLoading == 1)
        #expect(linkOutcomes == 1)
    }

    func checkCancelledRefreshReleasesAnnouncementOwnership() async throws {
        let race = try linkRace(cachePrefix: "cancel-race")
        var refreshOutcomes = 0
        var linkLoading = 0
        var linkOutcomes = 0

        let refresh = Task { @MainActor in
            await RemoteMarkdownTabRefresh.refresh(
                identity: race.identity,
                documentID: race.tabID,
                in: race.sessionID,
                associatedWith: nil,
                sessionStore: race.store,
                selectingTab: true,
                announceOutcome: true,
                progress: race.progress,
                onAnnounceLoading: {},
                onAnnounceOutcome: { _ in refreshOutcomes += 1 },
                startAttempt: { race.freshAttempt(.refresh, for: $0, waiting: true) }
            )
        }
        await race.gate.waitUntilStarted()

        _ = await RemoteMarkdownDocumentLinkNavigation.open(
            url: race.link,
            from: race.source,
            in: race.sessionID,
            associatedWith: nil,
            sessionStore: race.store,
            coordinator: RemoteMarkdownDocumentLinkCoordinator(),
            startAttempt: { race.freshAttempt(.document, for: $0) },
            onAnnounceLoading: { linkLoading += 1 },
            onAnnounceOutcome: { _ in linkOutcomes += 1 },
            progress: race.progress
        )
        refresh.cancel()
        race.gate.open()
        _ = await refresh.value

        #expect(refreshOutcomes == 0)
        #expect(linkLoading == 0)
        #expect(linkOutcomes == 1)
    }
}

func preparedAttempt(
    consumer: RemoteMarkdownFetchCoordinator.Cohort.Consumer,
    outcome: RemoteMarkdownFetchOutcome?,
    cohort: RemoteMarkdownFetchCoordinator.Cohort,
    announcementSessionID: UUID? = nil
) -> RemoteMarkdownFetchCoordinator.PreparedAttempt {
    preparedAttempt(
        consumer: consumer,
        cohort: cohort,
        announcementSessionID: announcementSessionID
    ) { outcome }
}

func preparedAttempt(
    consumer: RemoteMarkdownFetchCoordinator.Cohort.Consumer,
    cohort: RemoteMarkdownFetchCoordinator.Cohort,
    announcementSessionID: UUID? = nil,
    operation: @escaping @Sendable () async -> RemoteMarkdownFetchOutcome?
) -> RemoteMarkdownFetchCoordinator.PreparedAttempt {
    .init(
        cohort: cohort,
        announcementSessionID: announcementSessionID,
        ownsAnnouncements: cohort.register(consumer, sessionID: announcementSessionID),
        task: Task { await operation() },
        isNew: true,
        onCoalesced: nil,
        onRegistered: nil
    )
}
