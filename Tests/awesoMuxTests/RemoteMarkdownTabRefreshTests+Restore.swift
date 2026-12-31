import AwesoMuxCore
import AwesoMuxTestSupport
import Dispatch
import Foundation
import Testing

@testable import awesoMux

extension RemoteMarkdownTabRefreshTests {
    @Test("scheduleRestoreRefresh kicks one fetch per remote tab")
    func scheduleRestoreRefreshFetchesEachRemoteTab() async throws {
        let identityA = remoteIdentity(path: "/repo/a.md")
        let identityB = remoteIdentity(path: "/repo/b.md")
        let pathA = "/tmp/awesomux-restore-a-\(UUID().uuidString).md"
        let pathB = "/tmp/awesomux-restore-b-\(UUID().uuidString).md"
        defer {
            RemoteSnapshotStalePolicy.note(nil, path: pathA)
            RemoteSnapshotStalePolicy.note(nil, path: pathB)
        }

        let store = try restoreStore(identityA: identityA, pathA: pathA, identityB: identityB, pathB: pathB)
        let box = RestoreFetchRecorder()
        let (changes, continuation) = AsyncStream<String>.makeStream()
        let observer = NotificationCenter.default.addObserver(
            forName: RemoteSnapshotStalePolicy.didChangeNotification, object: nil, queue: nil
        ) { notification in
            guard let change = notification.object as? RemoteSnapshotStalePolicy.Change,
                change.kind == .remoteStoppedRefreshing,
                change.path == pathA || change.path == pathB
            else { return }
            continuation.yield(change.path)
        }
        let timeout = DispatchWorkItem { continuation.finish() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: timeout)
        defer {
            timeout.cancel()
            continuation.finish()
            NotificationCenter.default.removeObserver(observer)
        }

        RemoteMarkdownTabRefresh.scheduleRestoreRefresh(for: store, automaticallyRefresh: true) { reference in
            box.add(reference.identity)
            let path = reference.identity.path.rawValue == "/repo/a.md" ? pathA : pathB
            return .cached(
                RemoteMarkdownSnapshot(
                    fileURL: URL(fileURLWithPath: path),
                    identity: reference.identity
                ),
                staleReason: .oversize
            )
        }

        await box.waitUntilTwo()

        var applied: Set<String> = []
        for await path in changes {
            applied.insert(path)
            if applied == Set([pathA, pathB]) { break }
        }
        #expect(applied == Set([pathA, pathB]))

        #expect(Set(box.snapshot) == Set([identityA, identityB]))
        #expect(RemoteSnapshotStalePolicy.bannerKind(path: pathA) == .remoteStoppedRefreshing)
        #expect(RemoteSnapshotStalePolicy.bannerKind(path: pathB) == .remoteStoppedRefreshing)
    }

    private func restoreStore(identityA: ResourceIdentity, pathA: String, identityB: ResourceIdentity, pathB: String) throws -> SessionStore
    {
        let store = SessionStore()
        let sessionID = store.addSession(workingDirectory: "/tmp")
        let session = try #require(store.session(id: sessionID))
        let terminalID = session.activePaneID
        _ = store.openDocumentPane(
            fileURL: URL(fileURLWithPath: pathA),
            in: sessionID,
            associatedWith: terminalID,
            remoteResourceIdentity: identityA
        )
        _ = store.openDocumentPane(
            fileURL: URL(fileURLWithPath: pathB),
            in: sessionID,
            associatedWith: terminalID,
            remoteResourceIdentity: identityB
        )
        _ = store.openDocumentPane(
            fileURL: URL(fileURLWithPath: "/tmp/local-\(UUID().uuidString).md"),
            in: sessionID,
            associatedWith: terminalID
        )
        return store
    }

    private final class RestoreFetchRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [ResourceIdentity] = []
        private var waiters: [SignalResumer] = []

        func add(_ identity: ResourceIdentity) {
            lock.lock()
            values.append(identity)
            let done = values.count >= 2
            let waiters = done ? self.waiters : []
            if done { self.waiters = [] }
            lock.unlock()
            for waiter in waiters {
                waiter.resume()
            }
        }

        var snapshot: [ResourceIdentity] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }

        func waitUntilTwo() async {
            await awaitSignal { continuation in
                lock.lock()
                if values.count >= 2 {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}
