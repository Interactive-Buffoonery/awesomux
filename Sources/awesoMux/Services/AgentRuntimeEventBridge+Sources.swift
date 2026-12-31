import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Darwin
import Foundation
import os

extension AgentRuntimeEventBridge {
    // MARK: - Dispatch source lifecycle

    /// Open the event file with `O_RDONLY | O_NOFOLLOW | O_CLOEXEC` and arm
    /// a kqueue-backed dispatch source on the descriptor used for the initial
    /// snapshot.
    /// `O_NOFOLLOW` closes a same-UID symlink-attack window between
    /// `touchEventFile` and `open` — defense-in-depth even though the parent
    /// dir is 0700.
    /// `O_CLOEXEC` keeps the FD from leaking into child processes spawned
    /// by ghostty surfaces.
    ///
    /// Returns false on `open()` failure so the caller can decide whether
    /// to keep or drop the corresponding watch entry.
    @discardableResult
    func startSource(for paneID: TerminalPane.ID) -> Bool {
        guard let watch = watches[paneID] else {
            return false
        }
        // Defensive: never stack two sources on the same watch.
        if watch.source != nil {
            tearDownSource(for: watch)
        }

        let fileDescriptor = open(watch.fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fileDescriptor >= 0 else {
            if shouldLogSourceFailure(for: watch) {
                Self.logger.error(
                    "failed to open event file for watching: \(watch.fileURL.path, privacy: .public) errno=\(errno, privacy: .public)"
                )
            }
            finishInitialSnapshotAfterSourceFailure(for: watch)
            scheduleSourceRetry(for: paneID)
            return false
        }

        // Verify what we opened is actually a regular file at the expected
        // path, then capture its inode so resume / re-arm paths can detect
        // out-of-band rotation.
        guard
            let generation = AgentRuntimeEventFile.validatedGeneration(
                fileDescriptor: fileDescriptor
            )
        else {
            if shouldLogSourceFailure(for: watch) {
                Self.logger.error(
                    "event file is not a regular file or fstat failed: \(watch.fileURL.path, privacy: .public)"
                )
            }
            close(fileDescriptor)
            finishInitialSnapshotAfterSourceFailure(for: watch)
            scheduleSourceRetry(for: paneID)
            return false
        }
        watch.inode = generation.inode

        guard captureInitialSnapshot(watch, generation: generation, fileDescriptor: fileDescriptor, paneID: paneID) else { return false }
        startWatching(watch, fileDescriptor: fileDescriptor, paneID: paneID)
        return true
    }
    private func captureInitialSnapshot(
        _ watch: Watch, generation: AgentRuntimeEventFile.Generation, fileDescriptor: Int32, paneID: TerminalPane.ID
    ) -> Bool {
        if case .pending = watch.initialSnapshotState {
            let bufferedEvent: AgentRuntimeEvent?
            if generation.size <= Self.maximumEventFileByteCount,
                let line = AgentRuntimeEventFile.readFinalCompleteNonemptyLine(
                    fileDescriptor: fileDescriptor,
                    size: generation.size,
                    maximumByteCount: AgentRuntimeEvent.maximumLineByteCount
                ),
                let event = AgentRuntimeEvent.parse(data: line),
                event.source != .unknown,
                event.phase == .sessionEnd
            {
                bufferedEvent = event
            } else {
                bufferedEvent = nil
            }

            initialSnapshotInterposer?(watch.fileURL)
            guard AgentRuntimeEventFile.validatedGeneration(fileDescriptor: fileDescriptor) == generation,
                AgentRuntimeEventFile.openForReading(at: watch.fileURL)?.generation == generation
            else {
                close(fileDescriptor)
                scheduleSourceRetry(for: paneID)
                return false
            }
            watch.offset = generation.size
            watch.initialSnapshotState = .captured(generation, bufferedEvent)
        }

        return true
    }
    private func startWatching(_ watch: Watch, fileDescriptor: Int32, paneID: TerminalPane.ID) {
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileDescriptor,
            eventMask: [.write, .extend, .delete, .rename],
            queue: DispatchQueue.main
        )

        // Set the cancel handler BEFORE anything that could early-return so
        // the FD always has a guaranteed exit. Cancel runs asynchronously on
        // the source's queue (.main) after `cancel()` is called and the
        // source has been resumed at least once.
        source.setCancelHandler {
            close(fileDescriptor)
        }

        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let mask = source.data
            MainActor.assumeIsolated {
                // Pin to this source generation. After a .delete/.rename
                // re-arm the watch's stored source is a new instance; a
                // stale fire from the old source must be a no-op.
                guard self.watches[paneID]?.source === source else { return }
                self.handleSourceEvent(paneID: paneID, mask: mask)
            }
        }

        watch.source = source
        watch.hasLoggedSourceFailure = false

        source.resume()
        pollRuntimeEvents(paneID: paneID)
        cancelSourceRetryIfUnneeded()
    }

    private func handleSourceEvent(
        paneID: TerminalPane.ID,
        mask: DispatchSource.FileSystemEvent
    ) {
        guard watches[paneID] != nil else {
            return
        }

        // The shipped helper truncates in place (see `recreateEventFile`), so
        // .delete / .rename only fire when something external rotates the
        // file out from under us. Drop the orphan FD and re-arm against the
        // current inode at the same path.
        if mask.contains(.delete) || mask.contains(.rename) {
            rebuildSource(for: paneID, resetOffset: true)
            return
        }

        pollRuntimeEvents(paneID: paneID)
    }

    /// Tear down + re-open the dispatch source against the file currently at
    /// `watch.fileURL`. Used after external rotation, after the truncate
    /// fallback, and when resume-time inode comparison detects a swap.
    func rebuildSource(for paneID: TerminalPane.ID, resetOffset: Bool) {
        guard let watch = watches[paneID] else { return }
        tearDownSource(for: watch)
        touchEventFile(at: watch.fileURL)
        if resetOffset {
            watch.offset = 0
            watch.trailingFragment = Data()
        }
        startSource(for: paneID)
    }

    /// Tear down a watch's dispatch source. Sources are resumed immediately
    /// after creation, so cancel always reaches the FD-closing handler.
    func tearDownSource(for watch: Watch) {
        guard let source = watch.source else {
            return
        }
        source.cancel()
        watch.source = nil
        watch.inode = 0
    }

    func scheduleSourceRetry(for paneID: TerminalPane.ID) {
        guard let watch = watches[paneID],
            watch.source == nil || watch.needsDrainRetry,
            sourceRetryTask == nil
        else {
            return
        }

        let exponent = min(sourceRetryAttempt, 7)
        let delay = min(
            Self.sourceRetryBaseDelay * (1 << exponent),
            Self.sourceRetryMaximumDelay
        )
        sourceRetryAttempt += 1
        sourceRetryTask = Task { @MainActor [weak self] in
            try? await ContinuousClock().sleep(for: delay)
            guard !Task.isCancelled, let self else {
                return
            }
            self.sourceRetryTask = nil
            let pendingPaneIDs = self.watches.compactMap { paneID, watch in
                watch.source == nil || watch.needsDrainRetry ? paneID : nil
            }
            for pendingPaneID in pendingPaneIDs {
                guard let watch = self.watches[pendingPaneID] else {
                    continue
                }
                if watch.source == nil {
                    self.touchEventFile(at: watch.fileURL, logFailure: false)
                    self.startSource(for: pendingPaneID)
                } else if watch.needsDrainRetry {
                    self.pollRuntimeEvents(paneID: pendingPaneID)
                }
            }
            if self.watches.values.allSatisfy({ $0.source != nil && !$0.needsDrainRetry }) {
                self.sourceRetryAttempt = 0
            } else if let pendingPaneID = self.watches.first(where: {
                $0.value.source == nil || $0.value.needsDrainRetry
            })?.key {
                self.scheduleSourceRetry(for: pendingPaneID)
            }
        }
    }

    func cancelSourceRetryIfUnneeded() {
        guard watches.values.allSatisfy({ $0.source != nil && !$0.needsDrainRetry }) else { return }
        sourceRetryTask?.cancel()
        sourceRetryTask = nil
        sourceRetryAttempt = 0
    }

    private func shouldLogSourceFailure(for watch: Watch) -> Bool {
        guard !watch.hasLoggedSourceFailure else { return false }
        watch.hasLoggedSourceFailure = true
        return true
    }

    private func finishInitialSnapshotAfterSourceFailure(for watch: Watch) {
        guard case .pending = watch.initialSnapshotState else { return }
        // No source descriptor means there is no trustworthy pre-watch byte
        // boundary. Drain from zero on recovery so events written after watch
        // creation cannot disappear into a later "initial" snapshot.
        watch.initialSnapshotState = .complete
    }
}
