import AwesoMuxTestSupport
import Foundation
import Testing
@testable import AwesoMuxCore
@testable import awesoMux

extension RemoteMarkdownReferenceTests {
    /// The journey PR #254 left open: a file caches successfully, the remote
    /// then grows past the cap, and the refetch serves the stale copy. The
    /// content is still the right thing to serve — losing it to a failure page
    /// would be worse — but the caller has to be able to tell this apart from a
    /// healthy cache hit, or the user reads a stale document with no signal.
    ///
    /// The whole outcome is compared rather than just the reason: `.cached`
    /// carrying the wrong snapshot would be a far worse bug than carrying the
    /// wrong reason, and asserting only the reason would not see it.

    @Test(
        "failure pages stay separate from recovered snapshots",
        arguments: [
            "initialFetchFailureStillCreatesFailureSnapshot", "repeatedFailuresNeverServeTheFailureDocumentAsACachedSnapshot",
            "aSuccessfulRefetchAfterAFailureMovesBackToTheSnapshotPath",
        ])
    func failureRecovery(scenario: String) async throws {
        switch scenario {
        case "initialFetchFailureStillCreatesFailureSnapshot":
            try await checkInitialFetchFailureStillCreatesFailureSnapshot()
        case "repeatedFailuresNeverServeTheFailureDocumentAsACachedSnapshot":
            try await checkRepeatedFailuresNeverServeTheFailureDocumentAsACachedSnapshot()
        case "aSuccessfulRefetchAfterAFailureMovesBackToTheSnapshotPath":
            try await checkASuccessfulRefetchAfterAFailureMovesBackToTheSnapshotPath()
        default: Issue.record("Unknown scenario: \(scenario)")
        }
    }

    private func checkInitialFetchFailureStillCreatesFailureSnapshot() async throws {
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
            fetchOverride: { _ in .nonZeroExit(1) }
        )

        let outcome = try #require(await fetcher.fetch(reference))
        let content = try String(contentsOf: outcome.snapshot.fileURL, encoding: .utf8)

        #expect(outcome == .failureDocument(outcome.snapshot, reason: .connection))
        #expect(content.contains("# Couldn't fetch remote Markdown"))
    }

    private func checkRepeatedFailuresNeverServeTheFailureDocumentAsACachedSnapshot() async throws {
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
            fetchOverride: { _ in .nonZeroExit(1) }
        )

        let first = try #require(await fetcher.fetch(reference))
        let second = try #require(await fetcher.fetch(reference))

        #expect(second == .failureDocument(second.snapshot, reason: .connection))
        #expect(first.snapshot.fileURL == second.snapshot.fileURL)
        #expect(
            second.snapshot.fileURL.lastPathComponent != fetcher.cacheFileName(for: reference)
        )
    }

    private func checkASuccessfulRefetchAfterAFailureMovesBackToTheSnapshotPath() async throws {
        let reference = try #require(
            RemoteMarkdownReference.make(payload: "/repo/README.md", pane: remotePane())
        )
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let failing = RemoteMarkdownSnapshotFetcher(
            cacheDirectoryURL: cacheDirectory,
            fetchOverride: { _ in .nonZeroExit(RemoteMarkdownSnapshotFetcher.RemoteReadExit.fileNotReadable) }
        )
        let successful = RemoteMarkdownSnapshotFetcher(
            cacheDirectoryURL: cacheDirectory,
            fetchOverride: { _ in .success(Data("recovered".utf8)) }
        )

        let failed = try #require(await failing.fetch(reference))
        let recovered = try #require(await successful.fetch(reference))

        #expect(failed == .failureDocument(failed.snapshot, reason: .notFound))
        #expect(recovered == .fresh(recovered.snapshot))
        #expect(recovered.snapshot.fileURL != failed.snapshot.fileURL)
        #expect(recovered.snapshot.fileURL.lastPathComponent == failing.cacheFileName(for: reference))
        #expect(try Data(contentsOf: recovered.snapshot.fileURL) == Data("recovered".utf8))
        // The orphaned failure page stays on disk until the prune sweep runs,
        // but it is at a name `cachedSnapshot` never looks up, so it can never
        // be served as the user's file.
        #expect(FileManager.default.fileExists(atPath: failed.snapshot.fileURL.path))
    }

    /// A cache written by a build that put the failure page at the snapshot path
    /// keeps being served back as a point-in-time copy of the user's file. The
    /// bug can only be observed by seeding that state, not by driving the
    /// current implementation, which never writes there.
    @Test func aLegacyFailurePageSittingAtTheSnapshotPathIsEvictedNotServed() async throws {
        let reference = try #require(
            RemoteMarkdownReference.make(payload: "/repo/README.md", pane: remotePane())
        )
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        // 0o700: production only ever creates this cache through
        // `validatedOwnerOnlyDirectory`, and the read-only paths refuse a
        // directory left group- or world-readable.
        try FileManager.default.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fetcher = RemoteMarkdownSnapshotFetcher(
            cacheDirectoryURL: cacheDirectory,
            fetchOverride: { _ in .nonZeroExit(1) }
        )
        let poisonedURL = cacheDirectory.appending(path: fetcher.cacheFileName(for: reference))
        try Data(
            """
            # Couldn't fetch remote Markdown

            awesoMux could not read `my-purple:/repo/README.md` using SSH.
            """.utf8
        ).write(to: poisonedURL)

        let outcome = try #require(await fetcher.fetch(reference))

        #expect(outcome == .failureDocument(outcome.snapshot, reason: .connection))
        #expect(outcome.snapshot.fileURL != poisonedURL)
        #expect(!FileManager.default.fileExists(atPath: poisonedURL.path))
    }

    /// A real snapshot must survive the legacy-page sweep: the sniff keys on the
    /// app-authored preamble, so ordinary Markdown that merely mentions the
    /// remote must still be served.
    @Test func aRealCachedSnapshotIsNotMistakenForALegacyFailurePage() async throws {
        let reference = try #require(
            RemoteMarkdownReference.make(payload: "/repo/README.md", pane: remotePane())
        )
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let successful = RemoteMarkdownSnapshotFetcher(
            cacheDirectoryURL: cacheDirectory,
            fetchOverride: { _ in .success(Data("# Couldn't fetch remote Markdown, a note about that".utf8)) }
        )
        let failing = RemoteMarkdownSnapshotFetcher(
            cacheDirectoryURL: cacheDirectory,
            fetchOverride: { _ in .nonZeroExit(1) }
        )

        let fresh = try #require(await successful.fetch(reference))
        let refetched = try #require(await failing.fetch(reference))

        #expect(refetched == .cached(fresh.snapshot, staleReason: .connection))
    }

    /// The panel's missing multi-call journey: a first fetch fails, a later one
    /// succeeds. The outcome must flip to the snapshot path, and the failure
    /// page it leaves behind must not be reachable as a snapshot.

    @Test(
        "read failures distinguish file verdicts, cap breaches, and connectivity",
        arguments: [
            "oversizeExitCodeExplainsTheSizeCapInsteadOfConnectivity", "shellReservedExitStatusesAreNotFileVerdicts",
            "aMissingRemoteFileNamesTheFileNotTheNetwork", "truncatedOutputIsTreatedAsOversizeNotAConnectionFailure",
            "aTimeoutThatAlreadyBreachedTheCapIsOversizeNotConnectivity", "aTimeoutWithoutACapBreachStaysAConnectionFailure",
            "cleanReadOverTheCapIsTreatedAsOversize",
        ])
    func exitStatusReasons(scenario: String) async throws {
        switch scenario {
        case "oversizeExitCodeExplainsTheSizeCapInsteadOfConnectivity":
            let (content, reason) = try await failureDocument(
                for: .nonZeroExit(RemoteMarkdownSnapshotFetcher.RemoteReadExit.fileTooLarge)
            )

            #expect(reason == .oversize)
            #expect(content.contains("# Remote Markdown is too large"))
            #expect(content.contains("\(DocumentURLValidator.maxFileSizeMegabytes) MB size limit"))
            #expect(!content.contains("host is reachable"))
        case "shellReservedExitStatusesAreNotFileVerdicts":
            for status: Int32 in [1, 2, 126, 127, 255] {
                let (content, reason) = try await failureDocument(for: .nonZeroExit(status))

                #expect(reason == .connection)
                #expect(content.contains("# Couldn't fetch remote Markdown"))
            }
        case "aMissingRemoteFileNamesTheFileNotTheNetwork":
            let (content, reason) = try await failureDocument(
                for: .nonZeroExit(RemoteMarkdownSnapshotFetcher.RemoteReadExit.fileNotReadable)
            )

            #expect(reason == .notFound)
            #expect(content.contains("# Remote Markdown file not found"))
            #expect(content.contains("Check that the file still exists at that path"))
            #expect(!content.contains("host is reachable"))
        case "truncatedOutputIsTreatedAsOversizeNotAConnectionFailure":
            let (content, reason) = try await failureDocument(
                for: .outputTruncated(Data(repeating: 0x23, count: 8))
            )

            #expect(reason == .oversize)
            #expect(content.contains("# Remote Markdown is too large"))
            #expect(content.contains("\(DocumentURLValidator.maxFileSizeMegabytes) MB size limit"))
        case "aTimeoutThatAlreadyBreachedTheCapIsOversizeNotConnectivity":
            let (content, reason) = try await failureDocument(for: .timedOut(outputTruncated: true))

            #expect(reason == .oversize)
            #expect(content.contains("# Remote Markdown is too large"))
        case "aTimeoutWithoutACapBreachStaysAConnectionFailure":
            let (content, reason) = try await failureDocument(for: .timedOut(outputTruncated: false))

            #expect(reason == .connection)
            #expect(content.contains("# Couldn't fetch remote Markdown"))
        case "cleanReadOverTheCapIsTreatedAsOversize":
            let (content, reason) = try await failureDocument(
                for: .success(
                    Data(repeating: 0x23, count: DocumentURLValidator.maxFileSizeBytes + 1)
                )
            )

            #expect(reason == .oversize)
            #expect(content.contains("# Remote Markdown is too large"))
        default: Issue.record("Unknown scenario: \(scenario)")
        }
    }

    /// `exit RemoteReadExit.fileNotReadable` is reached only after ssh connected
    /// and a remote shell ran — ssh reports its own connection failures as 255 —
    /// so blaming the network here sends the reader to fix the wrong thing.

    /// The runner classifies timeout ahead of truncation, so a read that blew
    /// the cap and then missed the deadline arrives as `.timedOut`. The cap
    /// breach is still proven, and it is the answer the reader needs.

    private func failureDocument(
        for result: BoundedCommandResult
    ) async throws -> (content: String, reason: RemoteMarkdownFailureReason) {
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
            fetchOverride: { _ in result }
        )

        let outcome = try #require(await fetcher.fetch(reference))
        guard case .failureDocument(let snapshot, let reason) = outcome else {
            Issue.record("Expected a failure document, got \(outcome)")
            throw ExpectationFailure.notAFailureDocument
        }
        let content = try String(contentsOf: snapshot.fileURL, encoding: .utf8)
        // Catches a literal that carries a `%arg` marker of its own. The
        // catalog is not a declared SwiftPM resource, so under `swift test`
        // `String(localized:)` always formats the literal.
        #expect(!content.contains("%arg"), "a source literal carried a placeholder marker: \(content)")
        #expect(content.contains("README.md"), "the page should name the file it is about: \(content)")
        // The code span around the origin is the seal on an attacker-influenced
        // value; `markdownInlineCode` only strips backticks, so an unbalanced
        // pair would let bracket/paren syntax through as a live link.
        #expect(
            content.contains("`my-purple:/repo/README.md`"),
            "the origin must reach the page inside a balanced code span: \(content)")
        return (content, reason)
    }
}
