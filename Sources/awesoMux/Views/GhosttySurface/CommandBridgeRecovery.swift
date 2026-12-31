import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxLocalAPI
import OSLog
import UnicodeHygiene

extension CommandBridgeEnactor {
    // MARK: - Ingress: process-exit callback

    /// Returns `true` when the enactor consumed the process-exit (bridge pane);
    /// `false` lets the host take its normal recycle/close path.
    func handleProcessExit(processAlive: Bool) -> Bool {
        // Recursion floor: the `.markExited` arm of `decideExitFromStatus` nils
        // `sessionID` and then re-enters `host.closeAfterProcessExit` to take the
        // normal clean-exit path. This nil check is what makes that re-entry fall
        // through instead of looping back into bridge supervision.
        guard sessionID != nil else {
            return recoverAttachedRuntimeDeathIfNeeded(processAlive: processAlive)
        }

        guard !processAlive else {
            return true
        }

        if exitProbeInFlight || exitResolutionPending {
            return true
        }

        if let exitCode = host.commandExitCache.exitCode {
            beginExitSupervision(exitCode: exitCode)
        } else {
            scheduleCloseResolution()
        }
        return true
    }

    /// libghostty's child-exited action is the prompt exit signal for every
    /// managed attach. Returns `true` when this pane took the exit over, which
    /// also tells libghostty to skip its own "Process exited. Press any key to
    /// close the terminal." screen.
    ///
    /// Setting a surface `command` forces `wait-after-command` on inside
    /// libghostty's embedded apprt, so the child's exit parks the surface at
    /// that screen and the close callback driving `handleProcessExit` does not
    /// fire until a key is pressed. A normal bridge pane usually notices through
    /// its status feed's `session-end` signal, but an attach client can die
    /// before writing it; direct-SSH fallback has no status feed at all. Without
    /// this, either path can sit behind a keypress.
    ///
    /// Claim the event synchronously but defer teardown one main-actor
    /// turn. `Surface.childExited` still reads the surface after this callback
    /// and may close it. Freeing it here would destroy the allocation under
    /// the Zig frame and join the IO thread that queued the message.
    func handleChildExited() -> Bool {
        // A non-nil bridge session is the managed-attach identity. Local-shell
        // fallback and session-repoint paths clear it before a plain shell can
        // receive this action, so an unsupervised local shell still returns
        // false.
        guard sessionID != nil else {
            return false
        }
        // Already supervising: claim the action anyway (suppressing libghostty's
        // screen is still right) but do not queue a second teardown.
        guard !exitProbeInFlight, !exitResolutionPending else {
            return true
        }
        // Latches against a second child-exited before the hop lands;
        // `beginExitSupervision` clears it.
        exitResolutionPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            // COMMAND_FINISHED is also delivered on a main-actor task and may
            // land after child-exited. Read the cache on this deferred turn so
            // statusless supervision sees that exit code before clearing it.
            self.beginExitSupervision(exitCode: self.host.commandExitCache.exitCode)
        }
        return true
    }

    private func recoverAttachedRuntimeDeathIfNeeded(processAlive: Bool) -> Bool {
        // The attach client can cache a normal-looking exit code while the pane
        // is still an established bridge pane. Treat the durable pane metadata as
        // authoritative here; clean shell exits clear it before re-entering the
        // normal close path.
        guard !processAlive,
            let currentPane = sessionStore.session(id: hostSessionID)?.layout.pane(id: paneID),
            (runtime.isCommandBridgeEnabled
                && currentPane.terminalBackendMetadata == AmxBackend.establishedSessionMetadata)
                || currentPane.terminalBackendMetadata == .amxRemoteCarrier
        else {
            return false
        }

        sessionID = currentPane.terminalSessionID
        latestSessionEndReason = .unknown
        latestSessionEndCode = nil
        errorLatched = false
        exitResolutionPending = false
        exitProbeInFlight = true
        host.commandExitCache.clear()

        if host.hasNativeSurface {
            host.disposeNativeSurface(resetHostedLayer: true)
        }

        decideExitFromStatus()
        return true
    }

    // MARK: - Manual reconnect

    /// User-initiated reconnect from the disconnected overlay. Mirrors
    /// the `.respawnFresh` arm's re-attach mechanically — no new spawn path — but
    /// is driven by a click instead of a status event.
    func beginManualReconnect() {
        // Idempotence: the first click clears the latch, so a racing second
        // click no-ops here (the disabled "Reconnecting…" button is the second
        // line of defense). Also refuse while an exit probe/resolution is still
        // in flight — that path will drive its own decision. The
        // `remoteReconnect != nil` guard is load-bearing now that the palette
        // "Reconnect Remote Pane" command is a second caller: it must no-op on a
        // pane that isn't showing the disconnected overlay.
        guard errorLatched,
            !exitProbeInFlight,
            !exitResolutionPending,
            sessionStore.session(id: hostSessionID)?
                .layout.pane(id: paneID)?.remoteReconnect != nil
        else {
            return
        }
        // An explicit user retry earns a full crash budget; otherwise a
        // budget-exhausted `.error` (the only way a remote pane latches) would
        // re-cap on the very first respawn.
        respawnLedger.refillBudget()
        errorLatched = false
        // Flip the overlay to `.reconnecting` (keeping the captured target)
        // rather than clearing it: the disposed surface may be the window's only
        // native surface, so the respawn can take the deferred cold-start path.
        // The overlay stays painted until the `attached` confirmation covers
        // that gap. No-ops unless currently `.disconnected`.
        sessionStore.markPaneRemoteReconnecting(sessionID: hostSessionID, paneID: paneID)
        // Re-drive surface creation. `errorLatched = false` above reopens
        // `createSurfaceIfNeeded`'s guard; `prepareAttach` there rebuilds the
        // attach tail from live group state (current `remoteTarget`), so a
        // session moved between hosts dials the right one.
        host.scheduleSurfaceCreationIfNeeded()
    }

    // MARK: - Host teardown hooks

    /// The host is disposing its native surface. Stop the status watcher and
    /// cancel the pending budget refill — a disposed surface has, by definition,
    /// not yet proven uptime. Deliberately does NOT clear `statusChannel`,
    /// `latestSessionEndReason`, or the recovery record: exit supervision disposes
    /// the surface as the FRONT HALF of a respawn and then reads the channel +
    /// reason to make the policy decision.
    func notifyNativeSurfaceDisposed() {
        cancelCleanExitWatchDrain()
        finishDaemonAttachWaits()
        statusWatcher?.stop()
        budgetRefillWorkItem?.cancel()
        budgetRefillWorkItem = nil
    }

    /// The host is re-pointing at a different terminal session. Re-pointing
    /// invalidates the old status feed and respawn budget: stop the watcher and
    /// drop the channel, reason, and recovery record so a stale session-end can't
    /// drive the new session's exit decision.
    func handleSessionRepoint() {
        cancelCleanExitWatchDrain()
        runtime.clearSessionRestartNotice(for: paneID, afterLayout: true)
        let oldRecoverySessionID =
            recoveryRecord?.terminalSessionID
            ?? sessionID
        legacyExitProbeGeneration &+= 1
        tearDownBridgeGeneration(for: oldRecoverySessionID)
        // Consume-to-delete: the wrapper this file belonged to is no longer the
        // one this enactor supervises, so its status is meaningless and the file
        // would otherwise outlive every reader of it.
        discardRemoteOwnedExitStatusFile()
        sessionID = nil
        errorLatched = false
        exitResolutionPending = false
        exitProbeInFlight = false
        statusWatcher?.stop()
        statusWatcher = nil
        statusChannel = nil
        latestSessionEndReason = nil
        latestSessionEndCode = nil
        budgetRefillWorkItem?.cancel()
        budgetRefillWorkItem = nil
        if let oldRecoverySessionID {
            runtime.discardCommandBridgeRecoveryRecord(for: oldRecoverySessionID)
        }
    }

    /// Drops the pending attach's status file without reading it. Used by the
    /// teardown paths, which have no exit decision to make with it.
    func discardRemoteOwnedExitStatusFile() {
        guard let url = remoteOwnedExitStatusFile else { return }
        remoteOwnedExitStatusFile = nil
        _ = remoteOwnedExitStatusConsumer(url)
    }

    static func remoteFailureTail(_ text: String?) -> String? {
        guard let text else { return nil }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let scalars = normalized.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
            if scalar == "\n" || scalar == "\t" { return scalar }
            if scalar.properties.generalCategory == .spaceSeparator { return " " }
            return UnicodeHygiene.isDisallowedScalar(scalar) ? nil : scalar
        }
        var lines = String(String.UnicodeScalarView(scalars)).components(separatedBy: "\n").map {
            String($0.reversed().drop(while: { $0 == " " || $0 == "\t" }).reversed())
        }
        while lines.last == "" { lines.removeLast() }
        let bytes = lines.joined(separator: "\n").utf8.suffix(4096).drop(while: { $0 & 0xC0 == 0x80 })
        guard var tail = String(bytes: bytes, encoding: .utf8) else { return nil }
        while tail.hasPrefix("\n") { tail.removeFirst() }
        return UnicodeHygiene.containsVisibleScalar(tail) ? tail : nil
    }

    func markError(clearBackendMetadata: Bool = true, diagnosticText: String? = nil) {
        cancelCleanExitWatchDrain()
        finishDaemonAttachWaits()
        runtime.clearSessionRestartNotice(for: paneID)
        exitResolutionPending = false
        exitProbeInFlight = false
        errorLatched = true
        // A latched pane's bridge generation is dead — break it (teardown parity
        // with the local-shell-fallback and re-point paths, same session-id
        // fallback: the recovery record can outlive a nil'd `sessionID` in a
        // heal window). Idempotent; no-ops for a never-bridged pane.
        tearDownBridgeGeneration(for: recoveryRecord?.terminalSessionID ?? sessionID)
        // Clear the established-bridge metadata so the Path Bar's cwd poll stops
        // keying this pane as a live bridge pane — otherwise it keeps polling a
        // dead session id every ~4s forever after the error latch. A later
        // retry/recycle re-attach re-writes `established`, so the poll correctly
        // waits for re-confirmation. `updateTerminalBackendMetadata` no-ops when
        // already empty.
        if clearBackendMetadata {
            sessionStore.updateTerminalBackendMetadata(
                sessionID: hostSessionID,
                paneID: paneID,
                metadata: .empty
            )
        }
        sessionStore.recordPaneProcessError(
            in: hostSessionID,
            paneID: paneID,
            terminalIsFocused: host.terminalIsFocused,
            diagnosticText: diagnosticText
        )
        // A remote latch sets `remoteReconnect`, and the disconnected overlay
        // fires its own "Disconnected from <host>. Reconnect available."
        // announcement — the single voice for that transition. Suppress the
        // generic "Session error." here so VoiceOver doesn't speak both.
        let latchedRemoteReconnect =
            sessionStore.session(id: hostSessionID)?
            .layout.pane(id: paneID)?.remoteReconnect != nil
        if !latchedRemoteReconnect {
            announceErrorEntered()
        }
    }

}
