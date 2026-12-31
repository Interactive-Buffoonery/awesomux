import AwesoMuxCore
import AwesoMuxTestSupport
import Dispatch
import Foundation
import Testing

@testable import awesoMux

@MainActor
@Suite("Remote Markdown tab refresh", .serialized)
struct RemoteMarkdownTabRefreshTests {
    final class FetchGate: @unchecked Sendable {
        private let lock = NSLock()
        private var started: SignalResumer?
        private var release: SignalResumer?
        private var hasStarted = false
        private var isReleased = false

        func wait() async {
            markStarted()
            await waitForRelease()
        }

        func waitUntilStarted() async {
            await awaitSignal { continuation in
                lock.lock()
                if hasStarted {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                started = continuation
                lock.unlock()
            }
        }

        func open() {
            lock.lock()
            isReleased = true
            let release = release
            self.release = nil
            lock.unlock()
            release?.resume()
        }

        private func markStarted() {
            lock.lock()
            hasStarted = true
            let started = started
            self.started = nil
            lock.unlock()
            started?.resume()
        }

        private func waitForRelease() async {
            await awaitSignal { continuation in
                lock.lock()
                if isReleased {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                release = continuation
                lock.unlock()
            }
        }
    }

    func remoteIdentity(path: String = "/repo/doc.md") -> ResourceIdentity {
        ResourceIdentity(
            location: .remote(RemoteTarget(parsing: "devbox")!),
            path: ResourcePath(rawValue: path)
        )
    }

    func snapshot(
        path: String,
        identity: ResourceIdentity
    ) -> RemoteMarkdownSnapshot {
        RemoteMarkdownSnapshot(
            fileURL: URL(fileURLWithPath: path),
            identity: identity
        )
    }

    struct RemoteTab {
        let store: SessionStore
        let sessionID: TerminalSession.ID
        let tabID: DocumentPane.ID
    }

    func storeWithRemoteTab(
        identity: ResourceIdentity,
        cacheURL: URL
    ) throws -> RemoteTab {
        let store = SessionStore()
        let sessionID = store.addSession(workingDirectory: "/tmp")
        let session = try #require(store.session(id: sessionID))
        let terminalID = session.activePaneID
        let tabID = try #require(
            store.openDocumentPane(
                fileURL: cacheURL,
                in: sessionID,
                associatedWith: terminalID,
                remoteResourceIdentity: identity
            ))
        return RemoteTab(store: store, sessionID: sessionID, tabID: tabID)
    }

    @Test("restore without opt-in keeps saved tabs and never fetches")
    func restoreWithoutOptInKeepsSavedCopy() async throws {
        let path = "/tmp/restore-opt-out-\(UUID()).md"
        let setup = try storeWithRemoteTab(identity: remoteIdentity(), cacheURL: URL(fileURLWithPath: path))
        let store = setup.store
        let sessionID = setup.sessionID
        let tabID = setup.tabID
        defer { RemoteSnapshotStalePolicy.note(nil, path: path) }
        let localPath = "/tmp/local-\(UUID()).md"
        _ = store.openDocumentPane(fileURL: URL(fileURLWithPath: localPath), in: sessionID)
        let before = store.groups
        var fetches = 0
        RemoteMarkdownTabRefresh.scheduleRestoreRefresh(for: store, automaticallyRefresh: false) { _ in
            fetches += 1
            return nil
        }
        // Banner seeding must happen synchronously, before the restored view mounts.
        #expect(RemoteSnapshotStalePolicy.bannerKind(path: path) == .remoteNotRefreshed)
        #expect(RemoteSnapshotStalePolicy.bannerKind(path: localPath) == nil)
        #expect(fetches == 0)
        #expect(store.groups == before)

        // Manual Refresh still fetches when automatic launch fetch is off.
        let outcome = await RemoteMarkdownTabRefresh.refresh(
            identity: remoteIdentity(), documentID: tabID, in: sessionID,
            associatedWith: nil, sessionStore: store, selectingTab: false,
            fetch: { reference in
                fetches += 1
                return .fresh(RemoteMarkdownSnapshot(fileURL: URL(fileURLWithPath: path), identity: reference.identity))
            }
        )
        #expect(outcome != nil)
        #expect(fetches == 1)
        #expect(RemoteSnapshotStalePolicy.bannerKind(path: path) == nil)
    }

    @Test("restore without opt-in leaves failure pages without a saved-copy banner")
    func restoreWithoutOptInPreservesFailurePage() throws {
        let path = "/tmp/restore-opt-out-\(UUID()).failure.md"
        let setup = try storeWithRemoteTab(identity: remoteIdentity(), cacheURL: URL(fileURLWithPath: path))
        let store = setup.store
        RemoteMarkdownTabRefresh.scheduleRestoreRefresh(for: store, automaticallyRefresh: false)
        #expect(RemoteSnapshotStalePolicy.bannerKind(path: path) == nil)
    }

    let refreshFailedMessage =
        "Remote Markdown refresh failed. Showing the saved cached copy, which may be stale."

    /// Captures announcer output and can await one specific message, so a test
    /// can assert on the fire-and-forget restore sweep deterministically. The
    /// announcer poster is global and parallel suites post through it, so
    /// assertions count the sentence under test rather than the whole log.
    final class AnnouncementProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [String] = []

        func record(_ message: String) {
            lock.lock()
            messages.append(message)
            lock.unlock()
        }

        func count(of message: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return messages.filter { $0 == message }.count
        }
    }

}

extension RemoteMarkdownTabRefreshTests {
    @Test("restore targets collect every remote Markdown tab and skip local docs")
    func restoreTargetsCollectRemoteTabsOnly() throws {
        let store = SessionStore()
        let sessionID = store.addSession(workingDirectory: "/tmp")
        let session = try #require(store.session(id: sessionID))
        let terminalID = session.activePaneID
        let remoteIdentity = remoteIdentity()
        let cacheURL = URL(fileURLWithPath: "/tmp/remote-cache-\(UUID().uuidString).md")
        let tabID = try #require(
            store.openDocumentPane(
                fileURL: cacheURL,
                in: sessionID,
                associatedWith: terminalID,
                remoteResourceIdentity: remoteIdentity
            ))
        _ = store.openDocumentPane(
            fileURL: URL(fileURLWithPath: "/tmp/local-\(UUID().uuidString).md"),
            in: sessionID,
            associatedWith: terminalID
        )

        let targets = RemoteMarkdownTabRefresh.restoreTargets(in: store)

        #expect(targets.count == 1)
        #expect(targets[0].sessionID == sessionID)
        #expect(targets[0].documentID == tabID)
        #expect(targets[0].identity == remoteIdentity)
        #expect(targets[0].associatedTerminalPaneID == terminalID)
    }

    @Test("apply records the outcome through RemoteSnapshotStalePolicy")
    func applyRecordsThroughStalePolicy() throws {
        let identity = remoteIdentity()
        let path = "/tmp/awesomux-refresh-\(UUID().uuidString).md"
        defer { RemoteSnapshotStalePolicy.note(nil, path: path) }
        let setup = try storeWithRemoteTab(
            identity: identity,
            cacheURL: URL(fileURLWithPath: path)
        )
        let store = setup.store
        let sessionID = setup.sessionID

        RemoteMarkdownTabRefresh.apply(
            .cached(snapshot(path: path, identity: identity), staleReason: .oversize),
            in: sessionID,
            associatedWith: nil,
            sessionStore: store,
            selectingTab: false
        )

        #expect(
            RemoteSnapshotStalePolicy.bannerKind(path: path) == .remoteStoppedRefreshing)
    }

    @Test("apply with selectingTab false leaves the selected tab alone")
    func applyDoesNotStealSelection() throws {
        let identityA = remoteIdentity(path: "/repo/a.md")
        let identityB = remoteIdentity(path: "/repo/b.md")
        let pathA = "/tmp/awesomux-refresh-a-\(UUID().uuidString).md"
        let pathB = "/tmp/awesomux-refresh-b-\(UUID().uuidString).md"
        defer {
            RemoteSnapshotStalePolicy.note(nil, path: pathA)
            RemoteSnapshotStalePolicy.note(nil, path: pathB)
        }

        let store = SessionStore()
        let sessionID = store.addSession(workingDirectory: "/tmp")
        let session = try #require(store.session(id: sessionID))
        let terminalID = session.activePaneID
        let tabA = try #require(
            store.openDocumentPane(
                fileURL: URL(fileURLWithPath: pathA),
                in: sessionID,
                associatedWith: terminalID,
                remoteResourceIdentity: identityA
            ))
        let tabB = try #require(
            store.openDocumentPane(
                fileURL: URL(fileURLWithPath: pathB),
                in: sessionID,
                associatedWith: terminalID,
                remoteResourceIdentity: identityB
            ))
        // Applying B without selecting must leave A selected so this
        // assertion catches a selection steal.
        store.selectDocumentTab(tabID: tabA, in: sessionID)
        #expect(
            store.session(id: sessionID)?.layout.firstDocumentGroup?.selectedTabID == tabA)

        RemoteMarkdownTabRefresh.apply(
            .fresh(snapshot(path: pathB, identity: identityB)),
            in: sessionID,
            associatedWith: terminalID,
            sessionStore: store,
            selectingTab: false
        )

        #expect(
            store.session(id: sessionID)?.layout.firstDocumentGroup?.selectedTabID == tabA)
        #expect(tabB != tabA)
    }

    @Test("selecting apply heals a dead association; restore apply preserves nil")
    func applyHealsDeadAssociationOnlyWhenSelecting() throws {
        let identityLive = remoteIdentity(path: "/repo/live.md")
        let identityRestore = remoteIdentity(path: "/repo/restore.md")
        let pathLive = "/tmp/awesomux-refresh-heal-\(UUID().uuidString).md"
        let pathRestore = "/tmp/awesomux-refresh-preserve-\(UUID().uuidString).md"
        defer {
            RemoteSnapshotStalePolicy.note(nil, path: pathLive)
            RemoteSnapshotStalePolicy.note(nil, path: pathRestore)
        }

        let store = SessionStore()
        let sessionID = store.addSession(workingDirectory: "/tmp")
        let session = try #require(store.session(id: sessionID))
        let terminalID = session.activePaneID
        // Restore remaps a missing pane id to nil; that is the dead
        // association footer Refresh and restore re-fetch both see.
        let liveTab = try openUnassociatedTab(in: store, sessionID: sessionID, path: pathLive, identity: identityLive)
        let restoreTab = try openUnassociatedTab(in: store, sessionID: sessionID, path: pathRestore, identity: identityRestore)
        #expect(
            store.session(id: sessionID)?.layout.firstDocumentGroup?
                .tab(id: liveTab)?.associatedTerminalPaneID == nil)
        #expect(
            store.session(id: sessionID)?.layout.firstDocumentGroup?
                .tab(id: restoreTab)?.associatedTerminalPaneID == nil)

        RemoteMarkdownTabRefresh.apply(
            .fresh(snapshot(path: pathLive, identity: identityLive)),
            in: sessionID,
            associatedWith: nil,
            sessionStore: store,
            selectingTab: true
        )
        RemoteMarkdownTabRefresh.apply(
            .fresh(snapshot(path: pathRestore, identity: identityRestore)),
            in: sessionID,
            associatedWith: nil,
            sessionStore: store,
            selectingTab: false
        )

        let group = try #require(store.session(id: sessionID)?.layout.firstDocumentGroup)
        #expect(group.tab(id: liveTab)?.associatedTerminalPaneID == terminalID)
        #expect(group.tab(id: restoreTab)?.associatedTerminalPaneID == nil)
    }

    private func openUnassociatedTab(in store: SessionStore, sessionID: TerminalSession.ID, path: String, identity: ResourceIdentity) throws
        -> DocumentPane.ID
    {
        try #require(
            store.openDocumentPane(
                fileURL: URL(fileURLWithPath: path),
                in: sessionID,
                associatedWith: nil,
                remoteResourceIdentity: identity,
                associationPolicy: .preserveNil
            ))
    }

    @Test(
        "each live cohort has exactly one outcome speaker",
        arguments: [
            "refreshThenLinkSharesAnnouncementOwnership", "linkThenRefreshSharesAnnouncementOwnership",
            "sameFileNilFetchKeepsLinkFailureAfterTabCloses", "cancelledRefreshDefersNilFailureToSameFileLink",
            "restoreDefersFailureToSameFileLink", "restoreUsesFetchCohortInsteadOfHistoricalDocumentProgress",
            "refreshDefersNilToFailurePresenter", "restoreFailureOwnershipIsSessionScoped", "laterRefreshCohortOwnsSuccess",
            "laterRefreshCohortOwnsFailure", "restoreKeepsSameCohortDocumentPresentationOwnership",
            "restoreDoesNotTakeSameFileLinkSuccessCues", "cancelledRefreshReleasesAnnouncementOwnership",
        ])
    func exactlyOneSpeaker(scenario: String) async throws {
        switch scenario {
        case "refreshThenLinkSharesAnnouncementOwnership":
            try await checkRefreshThenLinkSharesAnnouncementOwnership()
        case "linkThenRefreshSharesAnnouncementOwnership":
            try await checkLinkThenRefreshSharesAnnouncementOwnership()
        case "sameFileNilFetchKeepsLinkFailureAfterTabCloses":
            try await checkSameFileNilFetchKeepsLinkFailureAfterTabCloses()
        case "cancelledRefreshDefersNilFailureToSameFileLink":
            try await checkCancelledRefreshDefersNilFailureToSameFileLink()
        default:
            try await checkRefreshAndRestoreOwnership(scenario)
        }
    }

    private func checkRefreshAndRestoreOwnership(_ scenario: String) async throws {
        switch scenario {
        case "restoreDefersFailureToSameFileLink":
            try await checkRestoreDefersFailureToSameFileLink()
        case "restoreUsesFetchCohortInsteadOfHistoricalDocumentProgress":
            try await checkRestoreUsesFetchCohortInsteadOfHistoricalDocumentProgress()
        case "refreshDefersNilToFailurePresenter":
            try await checkRefreshDefersNilToFailurePresenter()
        case "restoreFailureOwnershipIsSessionScoped":
            try await checkRestoreFailureOwnershipIsSessionScoped()
        case "laterRefreshCohortOwnsSuccess":
            try await checkLaterRefreshCohortOwnsSuccess()
        case "laterRefreshCohortOwnsFailure":
            try await checkLaterRefreshCohortOwnsFailure()
        case "restoreKeepsSameCohortDocumentPresentationOwnership":
            try await checkRestoreKeepsSameCohortDocumentPresentationOwnership()
        case "restoreDoesNotTakeSameFileLinkSuccessCues":
            try await checkRestoreDoesNotTakeSameFileLinkSuccessCues()
        case "cancelledRefreshReleasesAnnouncementOwnership":
            try await checkCancelledRefreshReleasesAnnouncementOwnership()
        default: Issue.record("Unknown scenario: \(scenario)")
        }
    }
}
