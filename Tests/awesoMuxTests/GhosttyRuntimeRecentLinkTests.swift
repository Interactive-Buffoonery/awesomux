import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

@MainActor
@Suite("Recent terminal link routing", .serialized)
struct GhosttyRuntimeRecentLinkTests {
    @Test func relativeMarkdownUsesCapturedPaneCurrentWorkingDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appending(path: "docs/readme.md")
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("# Test".utf8).write(to: fileURL)

        let setup = makeStore(workingDirectory: directory.path)
        let store = setup.store
        let session = setup.session
        let pane = setup.pane
        await GhosttyRuntime.openRecentLink(
            "docs/readme.md",
            in: session.id,
            associatedWith: pane.id,
            sessionStore: store
        )
        #expect(store.session(id: session.id)?.layout.firstDocumentGroup?.selectedTab?.fileURL == fileURL)
    }

    @Test func missingCapturedPaneFailsClosed() async {
        let setup = makeStore(workingDirectory: "/tmp")
        let store = setup.store
        let session = setup.session
        await GhosttyRuntime.openRecentLink(
            "readme.md",
            in: session.id,
            associatedWith: TerminalPane.ID(),
            sessionStore: store
        )
        #expect(store.session(id: session.id)?.layout.firstDocumentGroup == nil)
    }

    @Test func absoluteAndTildeMarkdownUseExistingResolutionGate() async throws {
        GhosttyRuntime.resetTerminalLinkOpenFailurePresenterForTesting()
        defer { GhosttyRuntime.resetTerminalLinkOpenFailurePresenterForTesting() }
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let absoluteFileURL = directory.appending(path: "readme.md")
        try Data("# Test".utf8).write(to: absoluteFileURL)
        let homeFileURL = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".awesomux-test-\(UUID().uuidString).md")
        try Data("# Test".utf8).write(to: homeFileURL)
        defer { try? FileManager.default.removeItem(at: homeFileURL) }

        let setup = makeStore(workingDirectory: "/tmp")
        let store = setup.store
        let session = setup.session
        let pane = setup.pane
        var routed: [URL] = []
        var rejectedCount = 0
        GhosttyRuntime.setOpenDocumentHandler { routed.append($0) }
        GhosttyRuntime.terminalLinkOpenFailurePresenter = { _ in rejectedCount += 1 }
        defer { GhosttyRuntime.setOpenDocumentHandler(nil) }

        await GhosttyRuntime.openRecentLink(
            absoluteFileURL.path,
            in: session.id,
            associatedWith: pane.id,
            sessionStore: store
        )
        await GhosttyRuntime.openRecentLink(
            "~/\(homeFileURL.lastPathComponent)",
            in: session.id,
            associatedWith: pane.id,
            sessionStore: store
        )
        await GhosttyRuntime.openRecentLink(
            "/tmp/run.sh",
            in: session.id,
            associatedWith: pane.id,
            sessionStore: store
        )
        #expect(routed.count == 2)
        #expect(routed.allSatisfy { $0.pathExtension == "md" })
        #expect(rejectedCount == 1)
    }

}

extension GhosttyRuntimeRecentLinkTests {
    @Test func unsupportedSchemeFailsClosed() async {
        GhosttyRuntime.resetTerminalLinkOpenFailurePresenterForTesting()
        defer { GhosttyRuntime.resetTerminalLinkOpenFailurePresenterForTesting() }
        let setup = makeStore(workingDirectory: "/tmp")
        let store = setup.store
        let session = setup.session
        let pane = setup.pane
        var routed: [URL] = []
        var didPresentFailure = false
        GhosttyRuntime.setOpenDocumentHandler { routed.append($0) }
        GhosttyRuntime.terminalLinkOpenFailurePresenter = { _ in didPresentFailure = true }
        defer { GhosttyRuntime.setOpenDocumentHandler(nil) }

        await GhosttyRuntime.openRecentLink(
            "javascript:alert(1)",
            in: session.id,
            associatedWith: pane.id,
            sessionStore: store
        )
        #expect(routed.isEmpty)
        #expect(store.session(id: session.id)?.layout.firstDocumentGroup == nil)
        #expect(didPresentFailure)
    }

    @Test(arguments: ["/srv/project/docs/readme.md"])
    func remoteMarkdownUsesCapturedPaneRoutingContext(path: String) async throws {
        GhosttyRuntime.resetRecentLinkRemoteSnapshotProviderForTesting()
        GhosttyRuntime.resetRemoteMarkdownFetchFailurePresenterForTesting()
        defer {
            GhosttyRuntime.resetRecentLinkRemoteSnapshotProviderForTesting()
            GhosttyRuntime.resetRemoteMarkdownFetchFailurePresenterForTesting()
        }
        let target = try #require(RemoteTarget(parsing: "deploy@example.com"))
        let pane = TerminalPane(
            title: "remote",
            workingDirectory: "/local",
            remoteWorkingDirectory: "/srv/project",
            executionPlan: .ssh(.init(target: target))
        )
        let session = makeSession(pane)
        let store = makeStore(session)
        var captured: RemoteMarkdownReference?
        GhosttyRuntime.recentLinkRemoteSnapshotProvider = { reference, _ in
            captured = reference
            return preparedRecentLinkAttempt { nil }
        }
        var didPresent = false
        GhosttyRuntime.remoteMarkdownFetchFailurePresenter = { view in
            #expect(view == nil)
            didPresent = true
        }

        await GhosttyRuntime.openRecentLink(
            path,
            in: session.id,
            associatedWith: pane.id,
            sessionStore: store
        )
        #expect(captured?.identity.location == .remote(target))
        #expect(captured?.identity.path.rawValue == "/srv/project/docs/readme.md")
        #expect(didPresent)
        #expect(store.session(id: session.id)?.layout.firstDocumentGroup == nil)
    }

    @Test func remoteMarkdownLineReferenceNeverFallsThroughToSameNamedLocalFile() async throws {
        GhosttyRuntime.resetRecentLinkRemoteSnapshotProviderForTesting()
        GhosttyRuntime.resetRemoteMarkdownFetchFailurePresenterForTesting()
        defer {
            GhosttyRuntime.resetRecentLinkRemoteSnapshotProviderForTesting()
            GhosttyRuntime.resetRemoteMarkdownFetchFailurePresenterForTesting()
        }
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("# Local impostor".utf8).write(to: directory.appending(path: "README.md"))

        let target = try #require(RemoteTarget(parsing: "deploy@example.com"))
        let pane = TerminalPane(
            title: "remote",
            workingDirectory: directory.path,
            remoteWorkingDirectory: "/srv/project",
            executionPlan: .ssh(.init(target: target))
        )
        let session = makeSession(pane)
        let store = makeStore(session)
        var captured: RemoteMarkdownReference?
        GhosttyRuntime.recentLinkRemoteSnapshotProvider = { reference, _ in
            captured = reference
            return preparedRecentLinkAttempt { nil }
        }
        // Stub the presenter: nil-provider-result now surfaces a fetch failure
        // (covered by remoteMarkdownUsesCapturedPaneRoutingContext), which would otherwise
        // block this test on a real NSAlert.
        GhosttyRuntime.remoteMarkdownFetchFailurePresenter = { _ in }

        await GhosttyRuntime.openRecentLink(
            "README.md:12",
            in: session.id,
            associatedWith: pane.id,
            sessionStore: store
        )

        #expect(captured == nil)
        #expect(store.session(id: session.id)?.layout.firstDocumentGroup == nil)
    }

    @Test func remoteRelativeMarkdownWithoutConfirmationDoesNotFetch() async throws {
        GhosttyRuntime.resetRemoteMarkdownRoutingFailurePresenterForTesting()
        defer { GhosttyRuntime.resetRemoteMarkdownRoutingFailurePresenterForTesting() }
        GhosttyRuntime.resetRecentLinkRemoteSnapshotProviderForTesting()
        defer { GhosttyRuntime.resetRecentLinkRemoteSnapshotProviderForTesting() }
        var fetched = false
        GhosttyRuntime.recentLinkRemoteSnapshotProvider = { _, _ in
            fetched = true
            return preparedRecentLinkAttempt { nil }
        }
        let target = try #require(RemoteTarget(parsing: "deploy@example.com"))
        let pane = TerminalPane(
            title: "remote",
            workingDirectory: "/local",
            remoteWorkingDirectory: "/stale/remote/cwd",
            executionPlan: .ssh(.init(target: target))
        )
        let session = makeSession(pane)
        let store = makeStore(session)
        var didPresent = false
        GhosttyRuntime.remoteMarkdownRoutingFailurePresenter = { view in
            #expect(view == nil)
            didPresent = true
        }

        await GhosttyRuntime.openRecentLink(
            "docs/readme.md",
            in: session.id,
            associatedWith: pane.id,
            sessionStore: store
        )

        #expect(!fetched)
        #expect(!didPresent)
        #expect(store.session(id: session.id)?.layout.firstDocumentGroup == nil)
    }

    @Test func remoteMarkdownShowsSurfaceSpinnerAndAnnouncesLoading() async throws {
        GhosttyRuntime.resetRecentLinkRemoteSnapshotProviderForTesting()
        GhosttyRuntime.resetRemoteMarkdownFetchFailurePresenterForTesting()
        RemoteMarkdownFetchProgressCoordinator.shared.resetForTesting()
        defer {
            GhosttyRuntime.resetRecentLinkRemoteSnapshotProviderForTesting()
            GhosttyRuntime.resetRemoteMarkdownFetchFailurePresenterForTesting()
            RemoteMarkdownFetchProgressCoordinator.shared.resetForTesting()
        }

        let setup = try remoteLinkSetup()
        let store = setup.store
        let session = setup.session
        let pane = setup.pane
        let (runtime, view) = linkSurface(setup)
        defer { runtime.discardAllSurfaces() }

        let hold = AsyncGate()
        var loadingAnnouncements = 0
        let previousPoster = TerminalAccessibilityAnnouncer.announcementPoster
        TerminalAccessibilityAnnouncer.setAnnouncementPosterForTesting { message, _ in
            if message == TerminalAccessibilityAnnouncer.remoteMarkdownLoadingAnnouncement {
                loadingAnnouncements += 1
            }
        }
        defer { TerminalAccessibilityAnnouncer.setAnnouncementPosterForTesting(previousPoster) }

        GhosttyRuntime.recentLinkRemoteSnapshotProvider = { _, _ in
            preparedRecentLinkAttempt {
                await hold.wait()
                return nil
            }
        }
        GhosttyRuntime.remoteMarkdownFetchFailurePresenter = { _ in }

        let openTask = Task { @MainActor in
            await GhosttyRuntime.openRecentLink(
                "/srv/project/docs/readme.md",
                in: session.id,
                associatedWith: pane.id,
                sessionStore: store
            )
        }

        #expect(
            await waitUntil {
                view.remoteMarkdownFetchProgressIndicator != nil
            }
        )
        await drainMainQueue(rounds: 2)
        #expect(loadingAnnouncements >= 1)

        hold.open()
        await openTask.value
        #expect(view.remoteMarkdownFetchProgressIndicator == nil)
        #expect(store.session(id: session.id)?.layout.firstDocumentGroup == nil)
    }

    private func remoteLinkSetup() throws -> RecentLinkFixture {
        let target = try #require(RemoteTarget(parsing: "deploy@example.com"))
        let pane = TerminalPane(
            title: "remote",
            workingDirectory: "/local",
            remoteWorkingDirectory: "/srv/project",
            executionPlan: .ssh(.init(target: target))
        )
        let session = makeSession(pane)
        let store = makeStore(session)
        return RecentLinkFixture(store: store, session: session, pane: pane)
    }

    private func linkSurface(_ setup: RecentLinkFixture) -> (GhosttyRuntime, GhosttySurfaceNSView) {
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
        let view = runtime.surfaceView(
            sessionStore: setup.store,
            session: setup.session,
            pane: setup.pane,
            enabledAgentRuntimeFileDropSources: [],
            grokIconEnabled: false
        )
        return (runtime, view)
    }

    private struct RecentLinkFixture {
        let store: SessionStore
        let session: TerminalSession
        let pane: TerminalPane
    }

    private func makeStore(
        workingDirectory: String
    ) -> RecentLinkFixture {
        let pane = TerminalPane(
            title: "pane",
            workingDirectory: workingDirectory,
            executionPlan: .local
        )
        let session = makeSession(pane)
        return RecentLinkFixture(store: makeStore(session), session: session, pane: pane)
    }

    private func makeSession(_ pane: TerminalPane) -> TerminalSession {
        TerminalSession(
            title: "session",
            workingDirectory: pane.workingDirectory,
            layout: .pane(pane),
            activePaneID: pane.id
        )
    }

    private func makeStore(_ session: TerminalSession) -> SessionStore {
        SessionStore(
            groups: [SessionGroup(name: "group", sessions: [session])],
            selectedSessionID: session.id
        )
    }
}

private func preparedRecentLinkAttempt(
    operation: @escaping @Sendable () async -> RemoteMarkdownFetchOutcome?
) -> RemoteMarkdownFetchCoordinator.PreparedAttempt {
    let cohort = RemoteMarkdownFetchCoordinator.Cohort()
    return .init(
        cohort: cohort,
        ownsAnnouncements: cohort.register(.other),
        task: Task { await operation() },
        isNew: true,
        onCoalesced: nil,
        onRegistered: nil
    )
}
