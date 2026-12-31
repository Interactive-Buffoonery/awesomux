import AwesoMuxCore
import AwesoMuxTestSupport
import Dispatch
import Foundation
import Testing

@testable import awesoMux

extension RemoteMarkdownTabRefreshTests {
    @Test("refresh refuses a closed tab and does not reopen it")
    func refreshIgnoresClosedTab() async throws {
        let identity = remoteIdentity()
        let path = "/tmp/awesomux-refresh-closed-\(UUID().uuidString).md"
        defer { RemoteSnapshotStalePolicy.note(nil, path: path) }
        let setup = try storeWithRemoteTab(
            identity: identity,
            cacheURL: URL(fileURLWithPath: path)
        )
        let store = setup.store
        let sessionID = setup.sessionID
        let tabID = setup.tabID
        store.closeDocumentPane(documentID: tabID, in: sessionID)
        #expect(store.session(id: sessionID)?.layout.firstDocumentGroup == nil)

        let outcome = await RemoteMarkdownTabRefresh.refresh(
            identity: identity,
            documentID: tabID,
            in: sessionID,
            associatedWith: nil,
            sessionStore: store,
            selectingTab: false,
            fetch: { _ in
                .fresh(snapshot(path: path, identity: identity))
            }
        )

        #expect(outcome == nil)
        #expect(store.session(id: sessionID)?.layout.firstDocumentGroup == nil)
        #expect(RemoteSnapshotStalePolicy.bannerKind(path: path) == nil)
    }

    @Test("refresh applies a failure document to the open tab")
    func refreshAppliesFailureDocument() async throws {
        let identity = remoteIdentity()
        let path = "/tmp/awesomux-refresh-ok-\(UUID().uuidString).md"
        let failurePath = "/tmp/awesomux-refresh-fail-\(UUID().uuidString).failure.md"
        defer {
            RemoteSnapshotStalePolicy.note(nil, path: path)
            RemoteSnapshotStalePolicy.note(nil, path: failurePath)
        }
        let setup = try storeWithRemoteTab(
            identity: identity,
            cacheURL: URL(fileURLWithPath: path)
        )
        let store = setup.store
        let sessionID = setup.sessionID
        let tabID = setup.tabID

        let outcome = await RemoteMarkdownTabRefresh.refresh(
            identity: identity,
            documentID: tabID,
            in: sessionID,
            associatedWith: nil,
            sessionStore: store,
            selectingTab: false,
            fetch: { _ in
                .failureDocument(
                    snapshot(path: failurePath, identity: identity),
                    reason: .connection
                )
            }
        )

        #expect(outcome != nil)
        let tab = try #require(
            store.session(id: sessionID)?.layout.firstDocumentGroup?.tab(id: tabID))
        #expect(tab.fileURL.standardizedFileURL.path == failurePath)
        #expect(RemoteSnapshotStalePolicy.bannerKind(path: failurePath) == nil)
    }

    @Test("a nil fetch notes failure only while the saved tab remains open", arguments: [false, true])
    func nilFetchOutcomeNotesPolicy(closeDuringFetch: Bool) async throws {
        let identity = remoteIdentity()
        let path = "/tmp/awesomux-refresh-nil-\(UUID().uuidString).md"
        defer { RemoteSnapshotStalePolicy.note(nil, path: path) }
        let setup = try storeWithRemoteTab(
            identity: identity,
            cacheURL: URL(fileURLWithPath: path)
        )
        let store = setup.store
        let sessionID = setup.sessionID
        let tabID = setup.tabID

        let outcome = await RemoteMarkdownTabRefresh.refresh(
            identity: identity,
            documentID: tabID,
            in: sessionID,
            associatedWith: nil,
            sessionStore: store,
            selectingTab: true,
            announceOutcome: closeDuringFetch,
            fetch: { _ in
                if closeDuringFetch { store.closeDocumentPane(documentID: tabID, in: sessionID) }
                return nil
            }
        )

        #expect(outcome == nil)
        #expect(RemoteSnapshotStalePolicy.bannerKind(path: path) == (closeDuringFetch ? nil : .remoteRefreshFailed))
        if !closeDuringFetch {
            #expect(
                store.session(id: sessionID)?.layout.firstDocumentGroup?
                    .tab(forRemoteResource: identity)?.fileURL.standardizedFileURL.path == path)
        }
    }

    @Test("restore admits distinct hosts before queued tabs on the same host")
    func restoreAdmissionInterleavesHosts() async throws {
        let hosts = ["alpha", "alpha", "alpha", "alpha", "beta", "beta", "gamma", "delta"]
        let store = SessionStore()
        let sessionID = store.addSession(workingDirectory: "/tmp")
        let paneID = try #require(store.session(id: sessionID)?.activePaneID)
        var paths: [ResourceIdentity: URL] = [:]
        for (index, host) in hosts.enumerated() {
            let identity = ResourceIdentity(
                location: .remote(try #require(RemoteTarget(parsing: host))),
                path: ResourcePath(rawValue: "/repo/doc-\(index).md")
            )
            let url = URL(fileURLWithPath: "/tmp/restore-fairness-\(UUID().uuidString).md")
            paths[identity] = url
            _ = try #require(
                store.openDocumentPane(
                    fileURL: url, in: sessionID, associatedWith: paneID,
                    remoteResourceIdentity: identity
                ))
        }
        let gates = hosts.map { _ in FetchGate() }
        var started: [ResourceIdentity] = []
        RemoteMarkdownTabRefresh.scheduleRestoreRefresh(for: store, automaticallyRefresh: true) { reference in
            let ordinal = started.count
            started.append(reference.identity)
            await gates[ordinal].wait()
            guard let fileURL = paths[reference.identity] else {
                Issue.record("Restore requested an unregistered resource identity")
                return nil
            }
            return .fresh(
                RemoteMarkdownSnapshot(
                    fileURL: fileURL, identity: reference.identity
                ))
        }
        await gates[3].waitUntilStarted()
        #expect(Set(started.compactMap { $0.remoteTarget?.sshDestination }).count == 4)
        for gate in gates { gate.open() }
        await gates[hosts.count - 1].waitUntilStarted()
        #expect(started.count == hosts.count)
        #expect(Set(started) == Set(paths.keys))
        for host in Set(hosts) {
            let actual = started.filter { $0.remoteTarget?.sshDestination == host }.map(\.path.rawValue)
            let expected = hosts.enumerated().filter { $0.element == host }.map { "/repo/doc-\($0.offset).md" }
            #expect(actual == expected)
        }
    }

    @Test("RemoteMarkdownReference.make(identity:) accepts supported remote Markdown only")
    func makeFromIdentity() {
        #expect(RemoteMarkdownReference.make(identity: remoteIdentity()) != nil)
        #expect(
            RemoteMarkdownReference.make(
                identity: ResourceIdentity(
                    location: .local,
                    path: ResourcePath(rawValue: "/tmp/local.md")
                )
            ) == nil
        )
        #expect(
            RemoteMarkdownReference.make(
                identity: ResourceIdentity(
                    location: .remote(RemoteTarget(parsing: "devbox")!),
                    path: ResourcePath(rawValue: "/repo/notes.txt")
                )
            ) == nil
        )
    }

    @Test("restore marks only the selected tab's target as selected")
    func selectedRestoreTargetIsTheVisibleTab() throws {
        let identity = remoteIdentity()
        let cacheURL = URL(fileURLWithPath: "/tmp/awesomux-restore-selected-\(UUID().uuidString).md")
        let setup = try storeWithRemoteTab(identity: identity, cacheURL: cacheURL)
        let store = setup.store
        let sessionID = setup.sessionID
        let target = try #require(RemoteMarkdownTabRefresh.restoreTargets(in: store).first)
        #expect(RemoteMarkdownTabRefresh.isSelectedRestoreTarget(target, in: store))

        // Open a local tab after the remote one: it becomes selected, so the
        // remote target is now a background tab and must not be spoken for.
        let session = try #require(store.session(id: sessionID))
        _ = store.openDocumentPane(
            fileURL: URL(fileURLWithPath: "/tmp/local-\(UUID().uuidString).md"),
            in: sessionID,
            associatedWith: session.activePaneID
        )
        #expect(!RemoteMarkdownTabRefresh.isSelectedRestoreTarget(target, in: store))
    }

    @Test("a nil fetch on a failure-page tab banners and speaks nothing")
    func nilFetchOnFailurePageIsSilent() async throws {
        let identity = remoteIdentity()
        let path = "/tmp/awesomux-failure-page-\(UUID().uuidString).failure.md"
        defer { RemoteSnapshotStalePolicy.note(nil, path: path) }
        let setup = try storeWithRemoteTab(
            identity: identity,
            cacheURL: URL(fileURLWithPath: path)
        )
        let store = setup.store
        let sessionID = setup.sessionID
        let tabID = setup.tabID

        let probe = AnnouncementProbe()
        let previous = TerminalAccessibilityAnnouncer.announcementPoster
        TerminalAccessibilityAnnouncer.setAnnouncementPosterForTesting { message, _ in
            probe.record(message)
        }
        defer { TerminalAccessibilityAnnouncer.setAnnouncementPosterForTesting(previous) }

        _ = await RemoteMarkdownTabRefresh.refresh(
            identity: identity,
            documentID: tabID,
            in: sessionID,
            associatedWith: nil,
            sessionStore: store,
            selectingTab: false,
            announceOutcome: true,
            announceFailure: true,
            fetch: { _ in nil }
        )

        // The tab shows the app-generated failure page, so "showing the last
        // copy that arrived" is not true — neither the banner nor the cue.
        #expect(RemoteSnapshotStalePolicy.bannerKind(path: path) == nil)
        #expect(probe.count(of: refreshFailedMessage) == 0)
    }
}
