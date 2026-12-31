import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation

extension AgentTranscriptLiveRefresh {
    // MARK: Running

    /// Runs until the transcript stops being followable or the enclosing
    /// `.task` is cancelled.
    func run() async {
        while !Task.isCancelled {
            guard let transcript = pinned else {
                guard let recoveryWatchURL else {
                    _ = await recoveryAttempt()
                    return
                }
                await recover(watching: recoveryWatchURL)
                return
            }

            switch await follow(transcript) {
            case .cancelled, .continueFollowing, .giveUp:
                return
            case .recover(let catchUp):
                let directory =
                    recoveryWatchURL
                    ?? transcript.resolvedURL.deletingLastPathComponent()
                await recover(watching: directory, catchUp: catchUp)
                return
            }
        }
    }

    /// Arms the provider hierarchy before probing, then authorizes at most one
    /// full exact-identity discovery per delivered filesystem event batch.
    func recover(
        watching directoryURL: URL,
        catchUp: Bool = true
    ) async {
        let (ticks, continuation) = AsyncStream.makeStream(
            of: Void.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        var eventGeneration = 0
        guard
            let stop = recoveryWatch(
                directoryURL,
                {
                    eventGeneration += 1
                    continuation.yield(())
                })
        else { return }
        let teardown = AgentTranscriptWatcherTeardown(stop)
        defer { teardown.stop() }

        let gate = self.gate
        await withTaskCancellationHandler {
            var shouldAttempt = catchUp
            var consumedEventGeneration = 0
            var iterator = ticks.makeAsyncIterator()
            while !Task.isCancelled {
                if !shouldAttempt {
                    repeat {
                        guard await iterator.next() != nil else { return }
                    } while eventGeneration <= consumedEventGeneration
                }
                shouldAttempt = false
                consumedEventGeneration = eventGeneration
                switch await recoveryAttempt() {
                case .none:
                    continue
                case .some(.recover):
                    shouldAttempt = true
                case .some(.continueFollowing):
                    guard let transcript = pinned, let catchUp = await recoveryAfterFollowing(transcript) else { return }
                    shouldAttempt = catchUp || eventGeneration > consumedEventGeneration
                default: return
                }
            }
        } onCancel: {
            continuation.finish()
            gate.invalidate()
            Task { @MainActor in teardown.stop() }
        }
    }

    func recoveryAfterFollowing(_ transcript: AgentTranscript) async -> Bool? {
        switch await follow(transcript, firstSourceFailureCatchUp: false) {
        case .cancelled, .continueFollowing, .giveUp: return nil
        case .recover(let catchUp): return catchUp
        }
    }
    /// One exact-identity discovery. `nil` means the recovery watcher remains
    /// armed for a later directory event.
    func recoveryAttempt() async -> Outcome? {
        guard !Task.isCancelled else { return .cancelled }
        guard sourceRecoveryFailures < Self.maximumRediscoveries else { return .giveUp }
        switch await discoverDetached() {
        case .success(let discovered):
            guard !Task.isCancelled else { return .cancelled }
            pinned = discovered
            onPin(discovered)
            return .continueFollowing
        case .failure(let reason):
            guard !Task.isCancelled else { return .cancelled }
            switch Self.response(to: .unavailable(reason)) {
            case .continueFollowing:
                assertionFailure("discovery cannot fail with a cache-write failure")
                return .giveUp
            case .giveUp:
                return .giveUp
            case .rediscover:
                sourceRecoveryFailures += 1
                return sourceRecoveryFailures >= Self.maximumRediscoveries ? .giveUp : nil
            }
        }
    }

    private func discoverDetached() async -> Result<AgentTranscript, AgentTranscriptUnavailable> {
        let discover = self.discover
        // Discovery walks the provider's session tree and opens a file; none of
        // that belongs on the main actor. Same priority as the render it feeds:
        // a render the user is watching must never wait behind lower-priority
        // work, and discovery is on the path to the first one.
        return await Task.detached(priority: .userInitiated) { await discover() }.value
    }

    /// Watches one pinned transcript and renders it on every event, one at a
    /// time.
    private func follow(
        _ transcript: AgentTranscript,
        firstSourceFailureCatchUp: Bool = true
    ) async -> Outcome {
        // `.bufferingNewest(1)` bounds concurrency, not frequency: a burst
        // collapses to one follow-up and the *last* append is never dropped,
        // which a "skip while a render is in flight" policy would strand. The
        // rate limit lives in the watcher's leading-edge window.
        let (ticks, continuation) = AsyncStream.makeStream(
            of: Void.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        var deliveredEventCount = 0
        guard
            let stop = watch(
                transcript.resolvedURL,
                {
                    deliveredEventCount += 1
                    continuation.yield(())
                })
        else {
            return .giveUp
        }
        let teardown = AgentTranscriptWatcherTeardown(stop)
        defer { teardown.stop() }

        let gate = self.gate
        return await withTaskCancellationHandler {
            // Catch-up render: the file can grow between discovery and the
            // watch being armed, and those bytes get no event of their own.
            if let outcome = await render(transcript) {
                if case .recover = outcome, !firstSourceFailureCatchUp {
                    return .recover(catchUp: deliveredEventCount > 0)
                }
                return outcome
            }
            // Sequential by construction — the body is awaited before the next
            // tick is consumed, so two renders never overlap.
            for await _ in ticks {
                if let outcome = await render(transcript) { return outcome }
            }
            return .cancelled
        } onCancel: {
            // `defer { continuation.finish() }` would be circular: it runs only
            // once iteration has already exited, and iteration is exactly what
            // needs to stop. `BridgeConnectionSupervisor.start()` carries the
            // same warning.
            continuation.finish()
            // Nothing can cancel a detached render that is already running;
            // superseding its stamp is what stops it writing.
            gate.invalidate()
            Task { @MainActor in teardown.stop() }
        }
    }

    /// One render pass. `nil` means "keep following".
    private func render(_ transcript: AgentTranscript) async -> Outcome? {
        guard !Task.isCancelled else { return .cancelled }
        let gate = self.gate
        let stamp = gate.claim()
        let refresh = self.refresh
        // Keep file reads and rendering off the main actor so scrolling stays
        // responsive. Use the same priority as discovery to avoid delaying the
        // render the user is waiting to see.
        let result = await Task.detached(priority: .userInitiated) {
            await refresh(transcript) { gate.isCurrent(stamp) }
        }.value
        guard !Task.isCancelled else { return .cancelled }

        switch result {
        case .success:
            // The budget counts consecutive failures, so a render that landed
            // clears whatever transient preceded it.
            sourceRecoveryFailures = 0
            return nil
        case .failure(let failure):
            switch Self.response(to: failure) {
            case .continueFollowing:
                return nil
            case .rediscover:
                return .recover(catchUp: true)
            case .giveUp: return .giveUp
            }
        }
    }
}
