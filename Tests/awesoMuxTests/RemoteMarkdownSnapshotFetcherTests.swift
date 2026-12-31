import AwesoMuxTestSupport
import Foundation
import Testing
@testable import AwesoMuxCore
@testable import awesoMux

@Suite
struct RemoteMarkdownReferenceTests {
    enum ExpectationFailure: Error {
        case notAFailureDocument
    }

    actor CallCounter {
        private(set) var count = 0

        func record() {
            count += 1
        }
    }

    actor AsyncGate {
        private var entryCount = 0
        private var entryWaiters: [(count: Int, continuation: SignalResumer)] = []
        private var releaseWaiters: [SignalResumer] = []
        private var isReleased = false

        func enterAndWait() async {
            entryCount += 1
            let ready = entryWaiters.filter { entryCount >= $0.count }
            entryWaiters.removeAll { entryCount >= $0.count }
            ready.forEach { $0.continuation.resume() }
            guard !isReleased else { return }
            await awaitSignal { releaseWaiters.append($0) }
        }

        func waitForEntries(_ count: Int) async {
            guard entryCount < count else { return }
            await awaitSignal { continuation in
                entryWaiters.append((count, continuation))
            }
        }

        func release() {
            isReleased = true
            let waiters = releaseWaiters
            releaseWaiters = []
            waiters.forEach { $0.resume() }
        }
    }

    actor AsyncSignal {
        private var isSignaled = false
        private var waiters: [SignalResumer] = []

        func signal() {
            isSignaled = true
            let pending = waiters
            waiters = []
            pending.forEach { $0.resume() }
        }

        func wait() async {
            guard !isSignaled else { return }
            await awaitSignal { waiters.append($0) }
        }

        func wasSignaled() -> Bool {
            isSignaled
        }
    }

    func remotePane(
        target: String = "my-purple",
        title: String = "alice@devbox:/repo",
        remoteHost: String? = "devbox",
        remoteSSHTarget: String? = nil,
        remoteWorkingDirectory: String? = nil
    ) -> TerminalPane {
        TerminalPane(
            title: title,
            workingDirectory: "/local",
            remoteHost: remoteHost,
            remoteSSHTarget: remoteSSHTarget,
            remoteWorkingDirectory: remoteWorkingDirectory,
            liveTerminalTitle: title,
            executionPlan: .ssh(SSHExecution(target: RemoteTarget(parsing: target)!))
        )
    }

    @Test func cacheIdentitySeparatesHostsAndUsers() throws {
        let fetcher = RemoteMarkdownSnapshotFetcher()
        let hostA = try #require(
            RemoteMarkdownReference.make(
                payload: "/repo/README.md",
                pane: remotePane(target: "host-a")
            ))
        let hostB = try #require(
            RemoteMarkdownReference.make(
                payload: "/repo/README.md",
                pane: remotePane(target: "host-b")
            ))
        let userA = try #require(
            RemoteMarkdownReference.make(
                payload: "/repo/README.md",
                pane: remotePane(target: "alice@host-a")
            ))

        #expect(fetcher.cacheFileName(for: hostA) != fetcher.cacheFileName(for: hostB))
        #expect(fetcher.cacheFileName(for: hostA) != fetcher.cacheFileName(for: userA))
    }

    /// The slot name must be preimage-resistant, not merely well-distributed:
    /// the remote path arrives in an OSC payload any process in the SSH'd pane
    /// can emit, so an invertible hash lets an attacker aim their content at a
    /// victim path's slot and have it served back as that victim's snapshot.
    /// 64-bit FNV-1a produced a variable-length 16-hex-max digest; this pins the
    /// full 128-bit width a truncated SHA-256 gives.

    @Test func fetchedSnapshotsUsePrivateFilesystemPermissions() async throws {
        let reference = try #require(
            RemoteMarkdownReference.make(
                payload: "/repo/README.md",
                pane: remotePane()
            ))
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let fetcher = RemoteMarkdownSnapshotFetcher(
            cacheDirectoryURL: cacheDirectory,
            fetchOverride: { _ in .success(Data("private plan".utf8)) }
        )

        let outcome = try #require(await fetcher.fetch(reference))
        let directoryAttributes = try FileManager.default.attributesOfItem(
            atPath: cacheDirectory.path
        )
        let fileAttributes = try FileManager.default.attributesOfItem(
            atPath: outcome.snapshot.fileURL.path
        )

        #expect((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect((fileAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test(
        "SSH argv separates the target and quotes remote paths",
        arguments: ["shellSingleQuoteEscapesQuotes", "sshOptionParsingEndsBeforeDestination"])
    func argvInjection(scenario: String) async throws {
        switch scenario {
        case "shellSingleQuoteEscapesQuotes":
            #expect(RemoteMarkdownSnapshotFetcher.shellSingleQuoted("a'b.md") == "'a'\\''b.md'")
        case "sshOptionParsingEndsBeforeDestination":
            let arguments = RemoteMarkdownSnapshotFetcher.sshArguments(
                target: "-oProxyCommand=example",
                path: "/repo/README.md"
            )
            let delimiterIndex = try #require(arguments.firstIndex(of: "--"))

            #expect(arguments[delimiterIndex + 1] == "-oProxyCommand=example")
        default: Issue.record("Unknown scenario: \(scenario)")
        }
    }

    /// The remote script and the Swift classifier are one contract. This pins
    /// the shell half to the same symbols the classifier matches, and pins both
    /// clear of the statuses `/bin/sh` and ssh claim for themselves — a remote
    /// with a broken shell must never be reported as a verdict about the file.

    @Test(
        "failed refetches preserve snapshot bytes and the distinct stale reason",
        arguments: ["failedRefetchPreservesSuccessfulCachedSnapshot", "anOverCapRefetchReportsWhyTheCachedCopyIsStale"])
    func staleCache(scenario: String) async throws {
        switch scenario {
        case "failedRefetchPreservesSuccessfulCachedSnapshot":
            let reference = try #require(
                RemoteMarkdownReference.make(
                    payload: "/repo/README.md",
                    pane: remotePane()
                ))
            let cacheDirectory = FileManager.default.temporaryDirectory
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: cacheDirectory) }
            let successful = RemoteMarkdownSnapshotFetcher(
                cacheDirectoryURL: cacheDirectory,
                fetchOverride: { _ in .success(Data("last successful snapshot".utf8)) }
            )
            let failing = RemoteMarkdownSnapshotFetcher(
                cacheDirectoryURL: cacheDirectory,
                fetchOverride: { _ in .nonZeroExit(1) }
            )

            let first = try #require(await successful.fetch(reference))
            let refetched = try #require(await failing.fetch(reference))

            #expect(refetched == .cached(first.snapshot, staleReason: .connection))
            #expect(try Data(contentsOf: refetched.snapshot.fileURL) == Data("last successful snapshot".utf8))
        case "anOverCapRefetchReportsWhyTheCachedCopyIsStale":
            let reference = try #require(
                RemoteMarkdownReference.make(
                    payload: "/repo/README.md",
                    pane: remotePane()
                ))
            let cacheDirectory = FileManager.default.temporaryDirectory
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: cacheDirectory) }
            let successful = RemoteMarkdownSnapshotFetcher(
                cacheDirectoryURL: cacheDirectory,
                fetchOverride: { _ in .success(Data("the copy that fit".utf8)) }
            )
            let overCap = RemoteMarkdownSnapshotFetcher(
                cacheDirectoryURL: cacheDirectory,
                fetchOverride: { _ in
                    .nonZeroExit(RemoteMarkdownSnapshotFetcher.RemoteReadExit.fileTooLarge)
                }
            )

            let first = try #require(await successful.fetch(reference))
            let refetched = try #require(await overCap.fetch(reference))

            #expect(refetched == .cached(first.snapshot, staleReason: .oversize))
            // The retained content is the point — an explanation must not have
            // replaced it.
            #expect(try Data(contentsOf: refetched.snapshot.fileURL) == Data("the copy that fit".utf8))
        default: Issue.record("Unknown scenario: \(scenario)")
        }
    }

    @Test func symlinkedCacheRootRejectsCachedReuseAndWrites() async throws {
        let reference = try #require(
            RemoteMarkdownReference.make(payload: "/repo/README.md", pane: remotePane())
        )
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let destination = root.appending(path: "destination", directoryHint: .isDirectory)
        let cacheDirectory = root.appending(path: "remote-markdown", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: cacheDirectory, withDestinationURL: destination)
        let seededFetcher = RemoteMarkdownSnapshotFetcher(
            cacheDirectoryURL: destination,
            fetchOverride: { _ in .success(Data("seeded".utf8)) }
        )
        let seeded = try #require(await seededFetcher.fetch(reference))
        let seededURL = seeded.snapshot.fileURL
        #expect(FileManager.default.fileExists(atPath: seededURL.path))

        let failed = RemoteMarkdownSnapshotFetcher(
            cacheDirectoryURL: cacheDirectory,
            fetchOverride: { _ in .nonZeroExit(1) }
        )
        let successful = RemoteMarkdownSnapshotFetcher(
            cacheDirectoryURL: cacheDirectory,
            fetchOverride: { _ in .success(Data("replacement".utf8)) }
        )

        #expect(await failed.fetch(reference) == nil)
        #expect(await successful.fetch(reference) == nil)
        #expect(try Data(contentsOf: seededURL) != Data("replacement".utf8))
    }
}

extension RemoteMarkdownReferenceTests {
    @Test func concurrentFetchesForSameIdentityAreCoalesced() async throws {
        let reference = try #require(
            RemoteMarkdownReference.make(
                payload: "/repo/README.md",
                pane: remotePane()
            ))
        let counter = CallCounter()
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let operationGate = AsyncGate()
        let coalesced = AsyncSignal()
        let fetcher = RemoteMarkdownSnapshotFetcher(
            cacheDirectoryURL: cacheDirectory,
            fetchOverride: { _ in
                await counter.record()
                await operationGate.enterAndWait()
                return .success(Data("current".utf8))
            },
            onCoalescedFetch: { await coalesced.signal() }
        )

        let firstAttempt = fetcher.startAttempt(reference, consumer: .other)
        let first = Task { await firstAttempt.value() }
        await operationGate.waitForEntries(1)
        let secondAttempt = fetcher.startAttempt(reference, consumer: .document)
        let second = Task { await secondAttempt.value() }
        await coalesced.wait()
        await operationGate.release()
        let results = await [first.value, second.value]

        #expect(await counter.count == 1)
        #expect(firstAttempt.cohort === secondAttempt.cohort)
        #expect(firstAttempt.ownsAnnouncements)
        #expect(!secondAttempt.ownsAnnouncements)
        #expect(results[0].outcome?.snapshot.fileURL == results[1].outcome?.snapshot.fileURL)
        #expect(
            try Data(contentsOf: #require(results[0].outcome?.snapshot.fileURL))
                == Data("current".utf8)
        )
    }

    @Test func pruneWaitsForFetchRegisteredInTheSameCacheDirectory() async throws {
        let reference = try #require(
            RemoteMarkdownReference.make(payload: "/repo/README.md", pane: remotePane())
        )
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }

        let pruneEnumerated = AsyncSignal()
        let fetchRegistered = AsyncSignal()
        let fetchEntered = AsyncSignal()
        let pruneGate = AsyncGate()
        let fetcher = RemoteMarkdownSnapshotFetcher(
            cacheDirectoryURL: cacheDirectory,
            fetchOverride: { _ in
                await fetchEntered.signal()
                return .success(Data("fresh plan".utf8))
            },
            onFetchRegistered: { await fetchRegistered.signal() },
            onPruneEnumerated: {
                await pruneEnumerated.signal()
                await pruneGate.enterAndWait()
            }
        )
        let targetURL = cacheDirectory.appending(path: fetcher.cacheFileName(for: reference))
        let orphanURL = cacheDirectory.appending(path: "orphan.md")
        // 0o700: production only ever creates this cache through
        // `validatedOwnerOnlyDirectory`, and the read-only paths refuse a
        // directory left group- or world-readable.
        try FileManager.default.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try Data("stale plan".utf8).write(to: targetURL)
        try Data("orphan".utf8).write(to: orphanURL)

        fetcher.schedulePruneUnreferencedSnapshots(keeping: [])
        await pruneEnumerated.wait()

        let fetchTask = Task { await fetcher.fetch(reference) }
        await fetchRegistered.wait()
        #expect(!(await fetchEntered.wasSignaled()))

        await pruneGate.release()
        let outcome = try #require(await fetchTask.value)
        #expect(outcome.snapshot.fileURL == targetURL)
        #expect(FileManager.default.fileExists(atPath: targetURL.path))
        #expect(try Data(contentsOf: targetURL) == Data("fresh plan".utf8))
        #expect(!FileManager.default.fileExists(atPath: orphanURL.path))
    }
}
