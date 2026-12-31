import Foundation
import Testing
@testable import AwesoMuxCore
@testable import awesoMux

extension RemoteMarkdownDocumentLinkNavigationTests {
    @MainActor
    func checkOpenAnnouncesAtTopLandingForFragmentLinks() async throws {
        let store = SessionStore()
        let sessionID = store.addSession(workingDirectory: "/tmp")
        let source = remoteIdentity()
        let sourceURL = try installSource(source, in: sessionID, store: store)
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-md-link-fragment-\(UUID().uuidString).md")
        try "# sibling\n".write(to: cacheURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        var fragmentAnnouncements = 0
        func open(destination: String) async throws -> DocumentPane.ID? {
            let link = try #require(
                RemoteMarkdownReference.linkURL(
                    forMarkdownDestination: destination,
                    relativeTo: source
                )
            )
            return await RemoteMarkdownDocumentLinkNavigation.open(
                url: link,
                from: source,
                in: sessionID,
                associatedWith: nil,
                sessionStore: store,
                fetch: { reference in
                    let identity = ResourceIdentity(
                        location: reference.identity.location,
                        path: ResourcePath(rawValue: reference.remotePath)
                    )
                    return .fresh(
                        RemoteMarkdownSnapshot(fileURL: cacheURL, identity: identity)
                    )
                },
                onRoutingFailure: {
                    Issue.record("routing failure should not fire for a valid link")
                },
                onAnnounceLoading: {},
                onAnnounceFragmentOpened: { fragmentAnnouncements += 1 }
            )
        }

        let fragmented = try #require(await open(destination: "sibling.md#install"))
        #expect(fragmentAnnouncements == 1)
        // The fragment opens the same document a plain link would.
        let tab = try #require(
            store.session(id: sessionID)?.layout.firstDocumentGroup?.tab(id: fragmented)
        )
        #expect(tab.remoteResourceIdentity?.path.rawValue == "/repo/docs/sibling.md")

        _ = try #require(await open(destination: "sibling.md"))
        #expect(fragmentAnnouncements == 1)
    }

    @MainActor
    func checkOpenStaysSilentForFragmentWhenApplyReturnsNil() async throws {
        let store = SessionStore()
        let sessionID = store.addSession(workingDirectory: "/tmp")
        let source = remoteIdentity()
        let sourceURL = try installSource(source, in: sessionID, store: store)
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let link = try #require(
            RemoteMarkdownReference.linkURL(
                forMarkdownDestination: "sibling.md#install",
                relativeTo: source
            )
        )
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-md-link-fragment-nil-\(UUID().uuidString).md")
        try "# sibling\n".write(to: cacheURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        var fragmentAnnouncements = 0
        let openedID = await RemoteMarkdownDocumentLinkNavigation.open(
            url: link,
            from: source,
            in: sessionID,
            associatedWith: nil,
            sessionStore: store,
            fetch: { reference in
                store.closeSession(id: sessionID)
                let identity = ResourceIdentity(
                    location: reference.identity.location,
                    path: ResourcePath(rawValue: reference.remotePath)
                )
                return .fresh(
                    RemoteMarkdownSnapshot(fileURL: cacheURL, identity: identity)
                )
            },
            onAnnounceLoading: {},
            onAnnounceFragmentOpened: { fragmentAnnouncements += 1 }
        )
        #expect(openedID == nil)
        #expect(fragmentAnnouncements == 0)
    }

    @MainActor
    func checkOpenStaysSilentForFragmentWhenFetchReturnsStaleCache() async throws {
        let store = SessionStore()
        let sessionID = store.addSession(workingDirectory: "/tmp")
        let source = remoteIdentity()
        let sourceURL = try installSource(source, in: sessionID, store: store)
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let link = try #require(
            RemoteMarkdownReference.linkURL(
                forMarkdownDestination: "sibling.md#install",
                relativeTo: source
            )
        )
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-md-link-fragment-cached-\(UUID().uuidString).md")
        try "# sibling\n".write(to: cacheURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        var fragmentAnnouncements = 0
        _ = try #require(
            await RemoteMarkdownDocumentLinkNavigation.open(
                url: link,
                from: source,
                in: sessionID,
                associatedWith: nil,
                sessionStore: store,
                fetch: { reference in
                    let identity = ResourceIdentity(
                        location: reference.identity.location,
                        path: ResourcePath(rawValue: reference.remotePath)
                    )
                    return .cached(
                        RemoteMarkdownSnapshot(fileURL: cacheURL, identity: identity),
                        staleReason: .connection
                    )
                },
                onAnnounceLoading: {},
                onAnnounceFragmentOpened: { fragmentAnnouncements += 1 }
            )
        )
        #expect(fragmentAnnouncements == 0)
    }

    @MainActor
    func checkOpenStaysSilentForFragmentWhenFetchReturnsFailureDocument() async throws {
        let store = SessionStore()
        let sessionID = store.addSession(workingDirectory: "/tmp")
        let source = remoteIdentity()
        let sourceURL = try installSource(source, in: sessionID, store: store)
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let link = try #require(
            RemoteMarkdownReference.linkURL(
                forMarkdownDestination: "sibling.md#install",
                relativeTo: source
            )
        )
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-md-link-fragment-failure-\(UUID().uuidString).md")
        try "# Couldn't fetch remote Markdown\n".write(to: cacheURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        var fragmentAnnouncements = 0
        _ = try #require(
            await RemoteMarkdownDocumentLinkNavigation.open(
                url: link,
                from: source,
                in: sessionID,
                associatedWith: nil,
                sessionStore: store,
                fetch: { reference in
                    let identity = ResourceIdentity(
                        location: reference.identity.location,
                        path: ResourcePath(rawValue: reference.remotePath)
                    )
                    return .failureDocument(
                        RemoteMarkdownSnapshot(fileURL: cacheURL, identity: identity),
                        reason: .connection
                    )
                },
                onAnnounceLoading: {},
                onAnnounceFragmentOpened: { fragmentAnnouncements += 1 }
            )
        )
        #expect(fragmentAnnouncements == 0)
    }

    @MainActor
    func checkAlreadyOpenFragmentTargetScrollsAndAnnouncesAtTop() async throws {
        let store = SessionStore()
        let sessionID = store.addSession(workingDirectory: "/tmp")
        let source = remoteIdentity()
        let sourceURL = try installSource(source, in: sessionID, store: store)
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-md-link-reopen-\(UUID().uuidString).md")
        try "# sibling\n".write(to: cacheURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        var fragmentAnnouncements = 0
        var scrolledTabIDs: [DocumentPane.ID] = []
        func open(destination: String) async throws -> DocumentPane.ID? {
            let link = try #require(
                RemoteMarkdownReference.linkURL(
                    forMarkdownDestination: destination,
                    relativeTo: source
                )
            )
            return await RemoteMarkdownDocumentLinkNavigation.open(
                url: link,
                from: source,
                in: sessionID,
                associatedWith: nil,
                sessionStore: store,
                fetch: { reference in
                    let identity = ResourceIdentity(
                        location: reference.identity.location,
                        path: ResourcePath(rawValue: reference.remotePath)
                    )
                    return .fresh(
                        RemoteMarkdownSnapshot(fileURL: cacheURL, identity: identity)
                    )
                },
                onRoutingFailure: { Issue.record("routing failure should not fire") },
                onAnnounceLoading: {},
                onAnnounceFragmentOpened: { fragmentAnnouncements += 1 },
                onScrollFragmentTargetToTop: { tabID in
                    scrolledTabIDs.append(tabID)
                    return true
                }
            )
        }

        // First open mounts a new tab, so the at-top cue is true.
        _ = try #require(await open(destination: "sibling.md#install"))
        #expect(fragmentAnnouncements == 1)
        // Second open hits the already-open tab, resets it, then truthfully
        // announces the same visible landing.
        let reopened = try #require(await open(destination: "sibling.md#install"))
        #expect(scrolledTabIDs == [reopened])
        #expect(fragmentAnnouncements == 2)
    }
}
