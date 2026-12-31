import AwesoMuxCore
import AwesoMuxTestSupport
import Dispatch
import Foundation
import Testing

@testable import awesoMux

extension RemoteMarkdownTabRefreshTests {
    func checkSameFileNilFetchKeepsLinkFailureAfterTabCloses() async throws {
        let race = try linkRace(cachePrefix: "failure-race")
        var refreshFailures = 0
        var linkFailures = 0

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
                onAnnounceFailure: { refreshFailures += 1 },
                startAttempt: { _ in
                    preparedAttempt(consumer: .refresh, cohort: race.cohort) {
                        await race.gate.wait()
                        return nil
                    }
                }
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
            startAttempt: { _ in preparedAttempt(consumer: .document, outcome: nil, cohort: race.cohort) },
            onFetchFailure: { linkFailures += 1 },
            onAnnounceLoading: {},
            progress: race.progress
        )
        race.store.closeDocumentPane(documentID: race.tabID, in: race.sessionID)
        race.gate.open()
        _ = await refresh.value

        #expect(refreshFailures == 0)
        #expect(linkFailures == 1)
    }

    func checkCancelledRefreshDefersNilFailureToSameFileLink() async throws {
        let race = try linkRace(cachePrefix: "cancelled-failure")
        var refreshFailures = 0
        var linkFailures = 0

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
                onAnnounceFailure: { refreshFailures += 1 },
                startAttempt: { _ in
                    preparedAttempt(consumer: .refresh, cohort: race.cohort) {
                        await race.gate.wait()
                        return nil
                    }
                }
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
            startAttempt: { _ in preparedAttempt(consumer: .document, outcome: nil, cohort: race.cohort) },
            onFetchFailure: { linkFailures += 1 },
            onAnnounceLoading: {},
            progress: race.progress
        )
        refresh.cancel()
        race.gate.open()
        _ = await refresh.value

        #expect(refreshFailures == 0)
        #expect(linkFailures == 1)
    }

    func checkRestoreDefersFailureToSameFileLink() async throws {
        let race = try linkRace(cachePrefix: "restore-link-failure", consumers: [.restore, .document])
        var restoreFailures = 0
        var linkFailures = 0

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
                onAnnounceFailure: { restoreFailures += 1 },
                startAttempt: { _ in
                    preparedAttempt(consumer: .restore, cohort: race.cohort) {
                        await race.gate.wait()
                        return nil
                    }
                }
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
            startAttempt: { _ in preparedAttempt(consumer: .document, outcome: nil, cohort: race.cohort) },
            onFetchFailure: { linkFailures += 1 },
            onAnnounceLoading: {},
            progress: race.progress
        )
        race.gate.open()
        _ = await restore.value

        #expect(restoreFailures == 0)
        #expect(linkFailures == 1)
    }
}
