import AwesoMuxCore
import AwesoMuxTestSupport
import Dispatch
import Foundation
import Testing

@testable import awesoMux

extension RemoteMarkdownTabRefreshTests {
    func checkRestoreUsesFetchCohortInsteadOfHistoricalDocumentProgress() async throws {
        let identity = remoteIdentity()
        let cacheURL = URL(fileURLWithPath: "/tmp/awesomux-restore-next-cohort-\(UUID().uuidString).md")
        let setup = try storeWithRemoteTab(identity: identity, cacheURL: cacheURL)
        let store = setup.store
        let sessionID = setup.sessionID
        let tabID = setup.tabID
        let progress = RemoteMarkdownFetchProgressCoordinator()
        _ = progress.begin(sessionID: sessionID, identity: identity, origin: .document)
        let restoreCohort = RemoteMarkdownFetchCoordinator.Cohort()
        restoreCohort.add(.restore)
        var restoreFailures = 0

        _ = await RemoteMarkdownTabRefresh.refresh(
            identity: identity,
            documentID: tabID,
            in: sessionID,
            associatedWith: nil,
            sessionStore: store,
            selectingTab: false,
            announceFailure: true,
            progress: progress,
            onAnnounceFailure: { restoreFailures += 1 },
            startAttempt: { _ in preparedAttempt(consumer: .restore, outcome: nil, cohort: restoreCohort) }
        )
        progress.finish(sessionID: sessionID, identity: identity, origin: .document)

        #expect(restoreFailures == 1)
    }

    func checkRefreshDefersNilToFailurePresenter() async throws {
        let identity = remoteIdentity()
        let cacheURL = URL(fileURLWithPath: "/tmp/awesomux-refresh-presenter-\(UUID().uuidString).md")
        let setup = try storeWithRemoteTab(identity: identity, cacheURL: cacheURL)
        let store = setup.store
        let sessionID = setup.sessionID
        let tabID = setup.tabID
        let cohort = RemoteMarkdownFetchCoordinator.Cohort()
        _ = cohort.register(.failurePresenter, sessionID: sessionID)
        var failures = 0

        _ = await RemoteMarkdownTabRefresh.refresh(
            identity: identity,
            documentID: tabID,
            in: sessionID,
            associatedWith: nil,
            sessionStore: store,
            selectingTab: true,
            announceOutcome: true,
            onAnnounceLoading: {},
            onAnnounceFailure: { failures += 1 },
            startAttempt: { _ in
                preparedAttempt(
                    consumer: .refresh,
                    outcome: nil,
                    cohort: cohort,
                    announcementSessionID: sessionID
                )
            }
        )

        #expect(failures == 1)
        #expect(!cohort.claimOutcome(sessionID: sessionID))
    }

    func checkRestoreFailureOwnershipIsSessionScoped() async throws {
        let identity = remoteIdentity()
        let cacheURL = URL(fileURLWithPath: "/tmp/awesomux-restore-session-scope-\(UUID().uuidString).md")
        let setup = try storeWithRemoteTab(identity: identity, cacheURL: cacheURL)
        let store = setup.store
        let sessionID = setup.sessionID
        let tabID = setup.tabID
        let cohort = RemoteMarkdownFetchCoordinator.Cohort()
        _ = cohort.register(.failurePresenter, sessionID: UUID())
        var failures = 0

        _ = await RemoteMarkdownTabRefresh.refresh(
            identity: identity,
            documentID: tabID,
            in: sessionID,
            associatedWith: nil,
            sessionStore: store,
            selectingTab: false,
            announceFailure: true,
            onAnnounceFailure: { failures += 1 },
            startAttempt: { _ in
                preparedAttempt(
                    consumer: .restore,
                    outcome: nil,
                    cohort: cohort,
                    announcementSessionID: sessionID
                )
            }
        )

        #expect(failures == 1)
    }

    func checkLaterRefreshCohortOwnsSuccess() async throws {
        let identity = remoteIdentity()
        let cacheURL = URL(fileURLWithPath: "/tmp/awesomux-refresh-next-success-\(UUID().uuidString).md")
        let setup = try storeWithRemoteTab(identity: identity, cacheURL: cacheURL)
        let store = setup.store
        let sessionID = setup.sessionID
        let tabID = setup.tabID
        let progress = RemoteMarkdownFetchProgressCoordinator()
        _ = progress.begin(
            sessionID: sessionID,
            identity: identity,
            origin: .document
        )
        let refreshCohort = RemoteMarkdownFetchCoordinator.Cohort()
        refreshCohort.add(.refresh)
        var loading = 0
        var outcomes = 0

        _ = await RemoteMarkdownTabRefresh.refresh(
            identity: identity,
            documentID: tabID,
            in: sessionID,
            associatedWith: nil,
            sessionStore: store,
            selectingTab: true,
            announceOutcome: true,
            progress: progress,
            onAnnounceLoading: { loading += 1 },
            onAnnounceOutcome: { _ in outcomes += 1 },
            startAttempt: { reference in
                preparedAttempt(
                    consumer: .refresh,
                    outcome: .fresh(
                        RemoteMarkdownSnapshot(fileURL: cacheURL, identity: reference.identity)),
                    cohort: refreshCohort
                )
            }
        )

        #expect(loading == 1)
        #expect(outcomes == 1)
    }

    func checkLaterRefreshCohortOwnsFailure() async throws {
        let identity = remoteIdentity()
        let cacheURL = URL(fileURLWithPath: "/tmp/awesomux-refresh-next-failure-\(UUID().uuidString).md")
        let setup = try storeWithRemoteTab(identity: identity, cacheURL: cacheURL)
        let store = setup.store
        let sessionID = setup.sessionID
        let tabID = setup.tabID
        let progress = RemoteMarkdownFetchProgressCoordinator()
        _ = progress.begin(
            sessionID: sessionID,
            identity: identity,
            origin: .document
        )
        let refreshCohort = RemoteMarkdownFetchCoordinator.Cohort()
        refreshCohort.add(.refresh)
        var loading = 0
        var failures = 0

        _ = await RemoteMarkdownTabRefresh.refresh(
            identity: identity,
            documentID: tabID,
            in: sessionID,
            associatedWith: nil,
            sessionStore: store,
            selectingTab: true,
            announceOutcome: true,
            progress: progress,
            onAnnounceLoading: { loading += 1 },
            onAnnounceFailure: { failures += 1 },
            startAttempt: { _ in preparedAttempt(consumer: .refresh, outcome: nil, cohort: refreshCohort) }
        )

        #expect(loading == 1)
        #expect(failures == 1)
    }

    func checkRestoreKeepsSameCohortDocumentPresentationOwnership() async throws {
        let identity = remoteIdentity()
        let cacheURL = URL(fileURLWithPath: "/tmp/awesomux-restore-same-cohort-\(UUID().uuidString).md")
        let setup = try storeWithRemoteTab(identity: identity, cacheURL: cacheURL)
        let store = setup.store
        let sessionID = setup.sessionID
        let tabID = setup.tabID
        let progress = RemoteMarkdownFetchProgressCoordinator()
        _ = progress.begin(sessionID: sessionID, identity: identity, origin: .document)
        let sharedCohort = RemoteMarkdownFetchCoordinator.Cohort()
        sharedCohort.add(.document)
        sharedCohort.add(.restore)
        progress.finish(sessionID: sessionID, identity: identity, origin: .document)
        var restoreFailures = 0

        _ = await RemoteMarkdownTabRefresh.refresh(
            identity: identity,
            documentID: tabID,
            in: sessionID,
            associatedWith: nil,
            sessionStore: store,
            selectingTab: false,
            announceFailure: true,
            progress: progress,
            onAnnounceFailure: { restoreFailures += 1 },
            startAttempt: { _ in preparedAttempt(consumer: .restore, outcome: nil, cohort: sharedCohort) }
        )

        #expect(restoreFailures == 0)
    }
}
