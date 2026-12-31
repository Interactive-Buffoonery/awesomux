import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation
import Observation

extension BridgePermissionCoordinator {
    // MARK: - Shared resolution / publishing

    /// Resolves an id with a helper-driven terminal event (no decision from the
    /// app). `writeDenyFrame` is false for helper-resolved notices (the helper
    /// already resolved it).
    func resolveLocally(
        id: String,
        event: BridgePendingRequestMap.TerminalEvent,
        writeDenyFrame: Bool
    ) {
        let nowDate = now()
        guard let entry = pending.peek(id: id) else { return }
        let generation = context[id]?.generation
        guard case .resolved(_, let effective) = pending.resolve(id: id, event: event, now: nowDate) else {
            return
        }
        let previousHead = order.first
        clearBookkeeping(id: id)
        if writeDenyFrame, let generation {
            writeDecision(inReplyTo: id, decision: .deny, scope: .once, target: entry.target, generation: generation)
        }
        switch effective {
        case .expired:
            announcePermission(
                TerminalAccessibilityAnnouncer.permissionPromptTimedOutAnnouncement(
                    sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
                priority: .medium
            )
        case .cancelled, .connectionLost, .decisionApplied:
            announcePermission(
                TerminalAccessibilityAnnouncer.permissionPromptCancelledAnnouncement(
                    sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
                priority: .medium
            )
        }
        finishResolution(previousHead: previousHead)
    }

    /// After any removal: republish, announce a FIFO advancement if the head
    /// changed to a still-pending prompt, and reschedule the timer.
    func finishResolution(previousHead: String?) {
        publish()
        if let newHead = order.first, newHead != previousHead {
            announcePermission(
                TerminalAccessibilityAnnouncer.permissionPromptAdvancedAnnouncement(
                    sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
                priority: .medium
            )
        }
        rescheduleExpiry()
    }

    func clearBookkeeping(id: String) {
        order.removeAll { $0 == id }
        context[id] = nil
    }

    /// A new connection generation is a re-mint: the previous connection is dead.
    /// Retire its session grants AND its still-pending prompts locally — no frames
    /// to the dead fd, exactly like a connection loss — so a stale prompt can't
    /// keep consuming the cap/FIFO or be actioned onto a replaced fd.
    ///
    /// Defense in depth: the supervisor already fires `connectionLostSink` for the
    /// replaced connection *before* this generation's first frame reaches the
    /// frame sink, so in the normal flow the old pendings are already drained and
    /// this finds nothing stale. It keeps the coordinator correct even if that
    /// ordering ever regresses — and it means a later unscoped `handleConnectionLost`
    /// can't sweep a fresh generation's prompts, because the transition already
    /// retired only the superseded generation's state.
    func handleGenerationChange(to generation: BridgeConnectionActor.Generation) {
        guard latestGeneration != generation else { return }
        sessionGrants = sessionGrants.filter { $0.generation == generation }

        let stale = order.filter { context[$0]?.generation != generation }
        if !stale.isEmpty {
            let previousHead = order.first
            for id in stale {
                _ = pending.resolve(id: id, event: .connectionLost, now: now())
                clearBookkeeping(id: id)
            }
            announcePermission(
                TerminalAccessibilityAnnouncer.permissionPromptCancelledAnnouncement(
                    sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
                priority: .medium
            )
            finishResolution(previousHead: previousHead)
        }
        latestGeneration = generation
    }

    func rescheduleExpiry() {
        expiryTask?.cancel()
        expiryTask = nil
        guard let nearest = context.values.map(\.deadline).min() else { return }
        let delay = nearest.timeIntervalSince(now())
        // `Task {}` inherits this MainActor isolation, so `sleep` suspends on the
        // main actor and `processExpirations()` runs same-actor (no hop) — which
        // is exactly the serialization the one-authoritative-instance rule wants.
        expiryTask = Task { [weak self, waitForExpiry = sleep] in
            await waitForExpiry(delay)
            guard !Task.isCancelled else { return }
            // Re-check master switch on every timer fire so a mid-session
            // toggle-off drains live prompts without waiting for a new admit.
            if let self, !self.permissionEnabled() {
                self.drainAllWithDenyFrames(reason: .cancelled)
                return
            }
            self?.processExpirations()
        }
    }

    func writeDecision(
        inReplyTo: String,
        decision: PermissionDecision.Decision,
        scope: PermissionDecision.Scope,
        target: String,
        generation: BridgeConnectionActor.Generation
    ) {
        let envelope = BridgeEnvelope(
            token: expectedToken,
            session: expectedSession,
            id: "dec-\(UUID().uuidString)",
            ts: now().timeIntervalSince1970,
            message: .permissionDecision(
                PermissionDecision(inReplyTo: inReplyTo, decision: decision, scope: scope, target: target)
            )
        )
        sendDecision(envelope, generation)
    }

    func announcePermission(_ message: String, priority: NSAccessibilityPriorityLevel) {
        announce(message, priority)
    }

    // MARK: - Supporting value types

    struct PromptContext {
        let tool: String
        let target: String
        let summary: String?
        let generation: BridgeConnectionActor.Generation
        let deadline: Date
    }

    /// Exact-pair-plus-generation grant key. `Hashable` on all three fields, so a
    /// near-miss on tool or target — or a stale generation — simply doesn't match.
    struct SessionGrant: Hashable {
        let tool: String
        let target: String
        let generation: BridgeConnectionActor.Generation
    }
}
