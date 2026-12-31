import AwesoMuxConfig
import AwesoMuxCore
import CryptoKit
import Foundation
import SecureFileIO

// FileManager is documented as safe to use from multiple threads, but does not
// yet declare Sendable in Foundation. The remaining stored values are Sendable.
struct RemoteMarkdownSnapshotFetcher: @unchecked Sendable {
    var cacheDirectoryURL: URL = SessionPersistence.supportDirectoryURL
        .appending(path: "remote-markdown", directoryHint: .isDirectory)
    var runner = BoundedCommandRunner(
        executableCandidates: ["/usr/bin/ssh"],
        timeout: .seconds(8),
        maxOutputBytes: DocumentURLValidator.maxFileSizeBytes + 1
    )
    var transport: RemoteMarkdownTransport = .managed
    var admission: RemoteMarkdownFetchCoordinator.Admission?
    var fileManager: FileManager = .default
    var fetchOverride: (@Sendable (RemoteMarkdownReference) async -> BoundedCommandResult)?
    var onCoalescedFetch: (@Sendable () async -> Void)?
    var onFetchRegistered: (@Sendable () async -> Void)?
    var onPruneEnumerated: (@Sendable () async -> Void)?

    func fetch(_ reference: RemoteMarkdownReference) async -> RemoteMarkdownFetchOutcome? {
        await fetchAttempt(reference, consumer: .other).outcome
    }

    func fetchAttempt(
        _ reference: RemoteMarkdownReference,
        consumer: RemoteMarkdownFetchCoordinator.Cohort.Consumer
    ) async -> RemoteMarkdownFetchCoordinator.Attempt {
        await startAttempt(reference, consumer: consumer).value()
    }

    func startAttempt(
        _ reference: RemoteMarkdownReference,
        consumer: RemoteMarkdownFetchCoordinator.Cohort.Consumer,
        announcementSessionID: UUID? = nil
    ) -> RemoteMarkdownFetchCoordinator.PreparedAttempt {
        let key = RemoteMarkdownFetchCoordinator.Key(
            identity: reference.identity,
            cacheDirectoryPath: cacheDirectoryURL.standardizedFileURL.path,
            transport: transport
        )
        return RemoteMarkdownFetchCoordinator.shared.prepare(
            for: key,
            consumer: consumer,
            announcementSessionID: announcementSessionID,
            onCoalesced: onCoalescedFetch,
            onRegistered: onFetchRegistered,
            admission: admission
        ) {
            await fetchUncoordinated(reference)
        }
    }

    private func fetchUncoordinated(
        _ reference: RemoteMarkdownReference
    ) async -> RemoteMarkdownFetchOutcome? {
        let result = await fetchOutput(for: reference)
        if case .success(let output) = result, output.count <= DocumentURLValidator.maxFileSizeBytes {
            return write(output, at: cacheFileURL(for: reference), for: reference)
                .map(RemoteMarkdownFetchOutcome.fresh)
        }
        // Prefer retained content over a failure page, carrying the failure
        // reason so the pane can explain why the copy is stale.
        let reason = Self.failureReason(for: result)
        if let cached = cachedSnapshot(for: reference) {
            return .cached(cached, staleReason: reason)
        }
        let markdown = failureMarkdown(for: reference, reason: reason)
        return write(Data(markdown.utf8), at: failureFileURL(for: reference), for: reference)
            .map { .failureDocument($0, reason: reason) }
    }

    /// Exit statuses the remote script uses to report what it found. Above the
    /// range `/bin/sh` claims for its own syntax and startup failures (1, 2,
    /// 126, 127) so a remote with a broken shell cannot be misread as a verdict
    /// about the file, and clear of 255, which ssh reserves for its own
    /// connection failures. Interpolated into `remoteReadCommand` and matched in
    /// `failureReason` so the shell and Swift halves of the contract cannot
    /// drift apart.
    enum RemoteReadExit {
        static let fileNotReadable: Int32 = 20
        static let fileTooLarge: Int32 = 21
    }

    /// No `default:` — a new `BoundedCommandResult` case must break this build
    /// rather than silently landing in "connection problem".
    private static func failureReason(for result: BoundedCommandResult) -> RemoteMarkdownFailureReason {
        switch result {
        case .nonZeroExit(RemoteReadExit.fileTooLarge), .outputTruncated:
            // The script exits `fileTooLarge` when `wc -c` already sees an
            // oversize file, but the file can also grow between that check and
            // the `cat` that follows: the shell then exits 0 while the extra
            // bytes trip the runner's `maxFileSizeBytes + 1` cap. A capped read
            // is the same "too large" answer, not a connectivity failure.
            .oversize
        case .timedOut(let outputTruncated):
            // Same race, one step further: the read can also blow the cap and
            // then miss the deadline. The runner classifies that as a timeout,
            // but it already proved the output exceeded the cap.
            outputTruncated ? .oversize : .connection
        case .success(let data):
            // Only reachable over the cap; the caller took the under-cap case.
            data.count > DocumentURLValidator.maxFileSizeBytes ? .oversize : .connection
        case .nonZeroExit(RemoteReadExit.fileNotReadable):
            // Reachable only once ssh connected and a remote shell ran, so this
            // is definitively the file, not the network.
            .notFound
        case .nonZeroExit, .executableNotFound, .spawnFailure, .outputNotDrained:
            .connection
        }
    }

    func schedulePruneUnreferencedSnapshots(keeping referencedFileURLs: Set<URL>) {
        let fetcher = self
        RemoteMarkdownFetchCoordinator.shared.schedulePrune(
            for: cacheDirectoryURL.standardizedFileURL.path
        ) {
            await fetcher.pruneUnreferencedSnapshotsUncoordinated(keeping: referencedFileURLs)
        }
    }

    func pruneUnreferencedSnapshots(keeping referencedFileURLs: Set<URL>) async {
        let fetcher = self
        await RemoteMarkdownFetchCoordinator.shared.prune(
            for: cacheDirectoryURL.standardizedFileURL.path
        ) {
            await fetcher.pruneUnreferencedSnapshotsUncoordinated(keeping: referencedFileURLs)
        }
    }

    private func pruneUnreferencedSnapshotsUncoordinated(
        keeping referencedFileURLs: Set<URL>
    ) async {
        guard let entries = unreferencedSnapshotEntries(keeping: referencedFileURLs) else {
            return
        }
        await onPruneEnumerated?()
        removeSnapshotEntries(entries)
    }

    func pruneUnreferencedSnapshotsImmediately(keeping referencedFileURLs: Set<URL>) {
        guard let entries = unreferencedSnapshotEntries(keeping: referencedFileURLs) else {
            return
        }
        removeSnapshotEntries(entries)
    }

    private func unreferencedSnapshotEntries(keeping referencedFileURLs: Set<URL>) -> [URL]? {
        guard let cacheDirectoryURL = validatedCacheDirectory(createIfMissing: false) else { return nil }
        guard
            let entries = try? fileManager.contentsOfDirectory(
                at: cacheDirectoryURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return nil
        }
        let referencedPaths = Set(referencedFileURLs.map { $0.standardizedFileURL.path })
        return entries.filter { entry in
            guard !referencedPaths.contains(entry.standardizedFileURL.path) else {
                return false
            }
            guard ((try? entry.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile) == true else {
                return false
            }
            return true
        }
    }

    private func removeSnapshotEntries(_ entries: [URL]) {
        for entry in entries {
            try? fileManager.removeItem(at: entry)
        }
    }
}
