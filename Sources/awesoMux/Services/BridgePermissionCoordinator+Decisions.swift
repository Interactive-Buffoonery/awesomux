import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation
import Observation

extension BridgePermissionCoordinator {
    // MARK: - User decisions (banner buttons / focus command)

    /// The banner's Allow. `scope: .once` from the two-button banner; the
    /// coordinator supports `.session` grants for the auto-allow path and tests.
    func allowActive(scope: PermissionDecision.Scope = .once) {
        decideActive(allow: true, scope: scope)
    }

    /// The banner's Deny and the Escape early-deny path both land here.
    func denyActive() {
        decideActive(allow: false, scope: .once)
    }

    /// Applies a user decision to the presented (head) prompt.
    /// Keyboard path prefers `focusedPromptID` when set, and always routes
    /// through `decide` so arm-delay / master-switch gates apply.
    func decideActive(allow: Bool, scope: PermissionDecision.Scope) {
        if let focusedPromptID {
            decide(id: focusedPromptID, allow: allow, scope: scope)
            return
        }
        guard let id = order.first else { return }
        decide(id: id, allow: allow, scope: scope)
    }

    /// Bind decisions to the prompt the user saw. A second click can land
    /// in the same spot after the next prompt takes its place, so ignore a
    /// decision whose ID no longer matches the head of the queue.
    func allow(id: String, scope: PermissionDecision.Scope = .once) {
        decide(id: id, allow: true, scope: scope)
    }

    func deny(id: String) {
        decide(id: id, allow: false, scope: .once)
    }

    private func decide(id: String, allow: Bool, scope: PermissionDecision.Scope) {
        guard now() >= decisionsDisarmedUntil else { return }
        guard order.first == id else { return }
        applyUserDecision(id: id, allow: allow, scope: scope)
    }

    /// One-shot read of the focus-handoff record: true exactly once for the
    /// prompt that left the stage while owning the focus grant. The view
    /// consults this on prompt end — it is the only place the prompt ID is
    /// known unambiguously, immune to SwiftUI update coalescing.
    @discardableResult
    func consumeFocusHandoffOwnership(of promptID: String) -> Bool {
        guard resolvedFocusedPromptID == promptID else { return false }
        resolvedFocusedPromptID = nil
        return true
    }

    /// Drain every pending prompt with a deny frame (connection still live).
    func drainAllWithDenyFrames(reason: BridgePendingRequestMap.TerminalEvent) {
        let previousHead = order.first
        let ids = order
        guard !ids.isEmpty else { return }
        for id in ids {
            guard let entry = pending.peek(id: id) else { continue }
            let generation = context[id]?.generation
            _ = pending.resolve(id: id, event: reason, now: now())
            clearBookkeeping(id: id)
            if let generation {
                writeDecision(
                    inReplyTo: id,
                    decision: .deny,
                    scope: .once,
                    target: entry.target,
                    generation: generation
                )
            }
        }
        announcePermission(
            TerminalAccessibilityAnnouncer.permissionPromptCancelledAnnouncement(
                sessionTitle: paneTitle(),
                paneDescriptor: paneDescriptor()
            ),
            priority: .medium
        )
        finishResolution(previousHead: previousHead)
    }

    private func applyUserDecision(id: String, allow: Bool, scope: PermissionDecision.Scope) {
        // The integrations switch is live policy, not an attach-time snapshot.
        // If it turned off while a prompt was visible, a stale click or keypress
        // must fail closed rather than authorizing after the user disabled the
        // permission surface.
        if allow, !permissionEnabled() {
            applyUserDecision(id: id, allow: false, scope: .once)
            return
        }
        let nowDate = now()
        // peek before resolve so a decision that races past the deadline leaves
        // the map's atomicity to decide the outcome (deadline wins).
        guard let entry = pending.peek(id: id) else { return }
        let generation = context[id]?.generation
        guard case .resolved(_, let effective) = pending.resolve(id: id, event: .decisionApplied, now: nowDate) else {
            return
        }
        let previousHead = order.first
        clearBookkeeping(id: id)

        switch effective {
        case .expired:
            // The deadline already passed — the user's allow/deny is too late.
            if let generation {
                writeDecision(inReplyTo: id, decision: .deny, scope: .once, target: entry.target, generation: generation)
            }
            announcePermission(
                TerminalAccessibilityAnnouncer.permissionPromptTimedOutAnnouncement(
                    sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
                priority: .medium
            )
        case .decisionApplied:
            let decision: PermissionDecision.Decision = allow ? .allow : .deny
            if let generation {
                writeDecision(inReplyTo: id, decision: decision, scope: scope, target: entry.target, generation: generation)
                if allow, scope == .session {
                    sessionGrants.insert(SessionGrant(tool: entry.tool, target: entry.target, generation: generation))
                }
            }
            // Confirm the decision to VoiceOver: the success
            // path was the one terminal state left unspoken. A FIFO advance,
            // if one follows in `finishResolution`, reads naturally after this
            // ("Permission granted. Next permission request.").
            announcePermission(
                TerminalAccessibilityAnnouncer.permissionPromptDecidedAnnouncement(
                    allowed: allow, sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()
                ),
                priority: .medium
            )
        case .cancelled, .connectionLost:
            // `resolve` only ever returns these when explicitly asked; a user
            // decision asks for `.decisionApplied`, and the deadline override can
            // only yield `.expired`. Unreachable, but exhaustive by contract.
            break
        }
        finishResolution(previousHead: previousHead)
    }

    // MARK: - Expiry (queued clocks keep running)

    /// Expiry includes the deadline itself, even for prompts still in the queue.
    func processExpirations() {
        let previousHead = order.first
        let expired = pending.sweepExpired(now: now())
        for entry in expired {
            let generation = context[entry.id]?.generation
            clearBookkeeping(id: entry.id)
            if let generation {
                writeDecision(inReplyTo: entry.id, decision: .deny, scope: .once, target: entry.target, generation: generation)
            }
            announcePermission(
                TerminalAccessibilityAnnouncer.permissionPromptTimedOutAnnouncement(
                    sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
                priority: .medium
            )
        }
        finishResolution(previousHead: previousHead)
    }

    // MARK: - Connection loss

    /// `internal` (not `private`) so tests can exercise connection loss without
    /// minting a `BridgeConnectionActor.ConnectionID` (its initializer is
    /// `fileprivate`). Production reaches it only through `connectionLostSink`.
    func handleConnectionLost() {
        let hadActive = order.first != nil
        let drained = pending.drainAll()
        for entry in drained {
            // Do NOT write to the dead connection — default-deny is local only.
            clearBookkeeping(id: entry.id)
        }
        // The focus grant drains through `publish()` below, which records the
        // handoff for a prompt that leaves the stage still focused.
        if hadActive {
            let nowDate = now()
            let debounced =
                lastConnectionLostAnnouncedAt.map {
                    nowDate.timeIntervalSince($0) < Self.connectionLostAnnouncementDebounce
                } ?? false
            if !debounced {
                lastConnectionLostAnnouncedAt = nowDate
                announcePermission(
                    TerminalAccessibilityAnnouncer.permissionPromptCancelledAnnouncement(
                        sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
                    priority: .medium
                )
            }
        }
        // No FIFO advancement to announce — everything drained.
        expiryTask?.cancel()
        expiryTask = nil
        publish()
    }
}
