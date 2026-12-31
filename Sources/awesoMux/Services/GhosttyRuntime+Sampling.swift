import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPI
import Carbon.HIToolbox
import Darwin
import DesignSystem
import Foundation
import GhosttyKit
import Observation
import SwiftUI
import os

extension GhosttyRuntime {
    /// Refreshes one pane through its current bridge generation and applies the
    /// result only if every captured identity still names the live pane.
    @MainActor
    func refreshRemoteForegroundLiveness(
        workspaceID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        in store: SessionStore
    ) async {
        guard let pane = store.session(id: workspaceID)?.layout.pane(id: paneID),
            case .ssh(let execution) = pane.executionPlan,
            execution.persistenceOwner == .localAmx,
            pane.remoteConnectionHealth == .active,
            let context = bridgeGenerationRegistry?.probeContext(for: pane.terminalSessionID),
            pane.remoteConnectionGeneration == context.generation,
            context.remote == execution.target
        else {
            store.setRemoteForegroundLivenessSnapshot(nil, sessionID: workspaceID, paneID: paneID)
            return
        }

        let terminalSessionID = pane.terminalSessionID
        let remoteConnectivityEpoch = pane.remoteConnectivityEpoch
        let command = AmxBackend.bridgeHelperForegroundLivenessCommand(
            controlPath: context.controlPath,
            remote: context.remote,
            helperPath: context.helperPath,
            session: terminalSessionID
        )
        let sample = await remoteLivenessPoller.sample(
            key: .init(
                workspaceID: workspaceID,
                paneID: paneID,
                generation: context.generation,
                remoteConnectivityEpoch: remoteConnectivityEpoch
            ),
            command: command
        )

        guard let current = store.session(id: workspaceID)?.layout.pane(id: paneID),
            current.terminalSessionID == terminalSessionID,
            current.remoteConnectivityEpoch == remoteConnectivityEpoch,
            current.executionPlan.remoteTarget == context.remote,
            current.remoteConnectionHealth == .active,
            current.remoteConnectionGeneration == context.generation,
            bridgeGenerationRegistry?.currentToken(for: terminalSessionID) == context.generation
        else { return }

        let snapshot = sample.map {
            RemoteForegroundLivenessSnapshot(
                workspaceID: workspaceID,
                paneID: paneID,
                terminalSessionID: terminalSessionID,
                connectionGeneration: context.generation,
                liveness: $0.liveness,
                comm: $0.comm,
                sampledAt: Date()
            )
        }
        store.setRemoteForegroundLivenessSnapshot(snapshot, sessionID: workspaceID, paneID: paneID)
    }

    func setRemoteLivenessGeneration(
        _ connectionGeneration: String,
        for terminalSessionID: TerminalSessionID
    ) {
        guard
            let surface = surfaceViews.values.first(where: {
                $0.pane.terminalSessionID == terminalSessionID
            })
        else { return }
        surface.sessionStore.setRemoteForegroundLivenessGeneration(
            connectionGeneration,
            sessionID: surface.sessionID,
            paneID: surface.paneID
        )
    }

    /// Lands any title still inside its throttle window, so a quit within the
    /// window persists the pane's real title instead of an animation frame.
    /// Must run before `SessionPersistence.flush`.
    func flushPendingTerminalTitleWrites() {
        for surfaceView in surfaceViews.values {
            surfaceView.flushTerminalTitleThrottle()
        }
    }

    func noteSurfaceVisibility(paneID: TerminalPane.ID, isVisible: Bool) {
        if isVisible {
            visibleSurfaceSamplingPaneIDs.insert(paneID)
            startVisibleSurfaceSamplingIfNeeded()
        } else {
            visibleSurfaceSamplingPaneIDs.remove(paneID)
            stopVisibleSurfaceSamplingIfIdle()
        }
    }

    private func startVisibleSurfaceSamplingIfNeeded() {
        guard visibleSurfaceSamplingTask == nil,
            !visibleSurfaceSamplingPaneIDs.isEmpty
        else {
            return
        }
        let clock = visibleSurfaceSamplingClock
        visibleSurfaceSamplingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await clock.sleep(for: Self.visibleSurfaceSampleInterval)
                guard let self, !Task.isCancelled else { return }
                self.sampleVisibleSurfaceState()
            }
        }
    }

    func stopVisibleSurfaceSamplingIfIdle() {
        guard visibleSurfaceSamplingPaneIDs.isEmpty else { return }
        visibleSurfaceSamplingTask?.cancel()
        visibleSurfaceSamplingTask = nil
    }

    private func sampleVisibleSurfaceState() {
        let paneIDs = visibleSurfaceSamplingPaneIDs
        let visibleSurfaceViews = paneIDs.compactMap { paneID -> GhosttySurfaceNSView? in
            guard let surfaceView = surfaceViews[paneID] else {
                visibleSurfaceSamplingPaneIDs.remove(paneID)
                return nil
            }
            return surfaceView
        }
        stopVisibleSurfaceSamplingIfIdle()

        if !visibleSurfaceViews.isEmpty {
            // Include detached panes so their activity can still reach the sidebar.
            // Popup and floating panels can each have their own store.
            let snapshots = currentShellActivitySnapshots()
            var refreshedStores = Set<ObjectIdentifier>()
            for surfaceView in visibleSurfaceViews {
                let store = surfaceView.sessionStore
                if refreshedStores.insert(ObjectIdentifier(store)).inserted {
                    applyShellActivitySnapshots(snapshots, in: store)
                }
            }
            detectExitedAgents()
        }
        for surfaceView in visibleSurfaceViews {
            surfaceView.sampleAgentStateFromVisibleText()
            scheduleRemoteLivenessSampleIfNeeded(for: surfaceView)
        }
    }

    private func scheduleRemoteLivenessSampleIfNeeded(for surfaceView: GhosttySurfaceNSView) {
        let workspaceID = surfaceView.sessionID
        let paneID = surfaceView.paneID
        guard let pane = surfaceView.sessionStore.session(id: workspaceID)?.layout.pane(id: paneID),
            case .ssh(let execution) = pane.executionPlan,
            execution.persistenceOwner == .localAmx,
            pane.remoteConnectionHealth == .active
        else {
            lastRemoteLivenessSchedule[paneID] = nil
            return
        }
        let now = ContinuousClock.now
        if let last = lastRemoteLivenessSchedule[paneID],
            last.duration(to: now) < Self.remoteLivenessSampleInterval
        {
            return
        }
        lastRemoteLivenessSchedule[paneID] = now
        let store = surfaceView.sessionStore
        Task { @MainActor [weak self] in
            await self?.refreshRemoteForegroundLiveness(
                workspaceID: workspaceID,
                paneID: paneID,
                in: store
            )
        }
    }

    func localAPIHistory(paneID: UUID, limit: Int) async throws -> String {
        guard let view = surfaceViews[paneID], let surface = view.surface else { throw LocalAPIError.contextUnavailable }
        let address = UInt(bitPattern: surface)
        let limits = ScrollbackDumpPolicy.Limits.default
        let result = await scrollbackReadCoordinator.read(surfaceID: address) {
            ScrollbackDumpReader.read(maximumBytes: limit) { buffer, written in
                awesomux_surface_read_scrollback(
                    UnsafeMutableRawPointer(bitPattern: address),
                    Int(limits.maximumRows),
                    Int(limits.maximumEstimatedBytes / limits.estimatedBytesPerCell),
                    ScrollbackDumpPolicy.maximumNativePageBytes,
                    buffer.baseAddress!, buffer.count, &written
                )
            }
        }
        guard surfaceViews[paneID] === view, view.surface == surface else { throw LocalAPIError.staleTarget }
        switch result {
        case .loaded(let text): return text
        case .tooLarge, .recent: throw LocalAPIError.contextTooLarge
        case .busy, .failed: throw LocalAPIError.contextUnavailable
        }
    }

    func localAPIProcessSources() -> [UUID: LocalAPIProcessSource] {
        surfaceViews.compactMapValues { $0.localAPIProcessSource() }
    }

    /// Observed foreground process name (`p_comm`) for a pane, or nil when no
    /// usable evidence exists (no live surface, latched error, no bridge pid).
    func foregroundComm(in paneID: TerminalPane.ID) -> String? {
        guard let surfaceView = surfaceViews[paneID] else {
            Self.nudgeGateLogger.info(
                "nudge probe: no surface view for pane \(paneID.uuidString, privacy: .public)")
            return nil
        }
        let comm = surfaceView.documentNudgeForegroundComm()
        // Honors this chain's stated policy (ProcessLivenessProbe: "Pids/counts
        // only — never process names"): the name itself is `.private`, and the
        // always-visible part is whether it resolved. A denial where every
        // other probe passes is a name the allowlist doesn't know — npm's
        // `claude.exe` was exactly that — and `ps -o comm` prints a DIFFERENT
        // string than `p_comm` for it, so a developer who needs the literal
        // value must read it here with private-data logging enabled rather than
        // trust `ps`.
        Self.nudgeGateLogger.debug(
            "nudge probe: pane \(paneID.uuidString, privacy: .public) comm resolved \(comm != nil, privacy: .public) name \(comm ?? "nil", privacy: .private)"
        )
        return comm
    }

    /// CURRENT foreground-process incarnation for a pane, sampled fresh —
    /// pairs with `foregroundComm(in:)` as the other half of the document-nudge
    /// gate's generation check.
    func foregroundGeneration(in paneID: TerminalPane.ID) -> AgentForegroundIncarnation? {
        let observed = surfaceViews[paneID]?.documentNudgeForegroundGeneration()
        // The generation guard is the only deny in this chain that named no
        // guard in the log, which left a live "supported agent is waiting"
        // denial with no way to tell a never-minted stamp from a mismatched one.
        Self.nudgeGateLogger.debug(
            "nudge probe: pane \(paneID.uuidString, privacy: .public) observed generation \(observed.map { "pid \($0.pid) started \($0.startedAt)" } ?? "nil", privacy: .public), trusted \(self.verifiedWaitingForegroundGeneration(in: paneID).map { "pid \($0.pid) started \($0.startedAt)" } ?? "nil", privacy: .public)"
        )
        return observed
    }

    /// The foreground-process incarnation observed the last time a genuine
    /// provider hook confirmed `.waiting` on this pane, or nil if none has.
    /// See `terminalEventState.verifiedWaitingForegroundIncarnation` on
    /// `GhosttySurfaceNSView`.
    func verifiedWaitingForegroundGeneration(in paneID: TerminalPane.ID) -> AgentForegroundIncarnation? {
        surfaceViews[paneID]?.terminalEventState.verifiedWaitingForegroundIncarnation
    }

    /// INT-569 field diagnostics for the document-nudge evidence chain.
    nonisolated private static let nudgeGateLogger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "DocumentNudgeGate"
    )

    func applySecureInput(_ mode: SecureInputCoordinator.Mode, for paneID: TerminalPane.ID) {
        secureInputCoordinator.apply(mode, for: paneID)
    }

    func setSecureInputFocused(_ focused: Bool, for paneID: TerminalPane.ID) {
        secureInputCoordinator.setFocused(focused, for: paneID)
    }
}
