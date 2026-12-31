import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation
import Observation

/// Presents one permission prompt at a time in arrival order for one remote
/// attach. The helper's map is untrusted, so the app enforces its own cap and
/// denies excess requests without UI. Helper deadlines are per process and
/// resolution notices may never arrive. The app therefore times out queued
/// requests too, even before they reach the front.
///
/// Resolve requests synchronously in one main-actor `BridgePendingRequestMap`
/// before sending a decision. The first terminal event wins, so a late reply
/// must never be written. The send must not reenter a half-resolved map.
///
/// Session grants match the tool, target and connection generation. Tag writes
/// with that generation so a late reply cannot reach a replacement connection.
/// A disconnect denies pending requests locally without writing to the dead socket.
@MainActor
@Observable
final class BridgePermissionCoordinator {

    /// The prompt the banner renders — the head of the FIFO queue, or `nil` when
    /// nothing is pending. Only the display/authorization-relevant fields; the
    /// routing metadata (generation, deadline) stays private.
    struct ActivePrompt: Equatable, Identifiable {
        let id: String
        let tool: String
        let target: String
        let summary: String?
    }

    // MARK: - Observable presentation state (read by the banner)

    private(set) var activePrompt: ActivePrompt?
    /// Number of prompts waiting *behind* the active one. The banner shows this
    /// as a badge and exposes it to assistive tech via the stringsdict plural.
    private(set) var queuedCount: Int = 0
    /// Bumped by `requestFocus()` — the banner observes it to move focus to the
    /// active prompt (the single deliberate, user-initiated focus move). A token
    /// rather than a `Bool` so repeated requests each re-fire even if the banner
    /// never cleared the prior one.
    private(set) var focusRequestToken: Int = 0
    /// Keyboard Allow requires an explicit `requestFocus()` for this prompt.
    /// SwiftUI's `@FocusState` can survive banner replacement. `publish()`
    /// clears the grant when the presented ID changes, and `clearPromptFocus()`
    /// clears it when focus leaves the same prompt.
    private(set) var promptFocused: Bool = false

    // MARK: - Injected collaborators / bookkeeping (not observed)

    @ObservationIgnored let expectedToken: String
    @ObservationIgnored let expectedSession: String
    @ObservationIgnored let paneTitle: @MainActor @Sendable () -> String
    @ObservationIgnored let paneDescriptor: @MainActor @Sendable () -> String?
    @ObservationIgnored let now: @Sendable () -> Date
    /// Fire-and-forget decision write. Synchronous by design so a write stays
    /// inside this MainActor's atomic section (the async hop into the connection
    /// actor lives in the production closure, not here). Generation-tagged per connection.
    @ObservationIgnored let sendDecision: @MainActor @Sendable (BridgeEnvelope, BridgeConnectionActor.Generation) -> Void
    @ObservationIgnored let announce: @MainActor @Sendable (String, NSAccessibilityPriorityLevel) -> Void
    /// Consent can change after attach. Recheck it for each request and
    /// before allowing a prompt that was already visible when consent changed.
    @ObservationIgnored let permissionEnabled: @MainActor @Sendable () -> Bool
    @ObservationIgnored private let pendingCountChanged: @MainActor @Sendable (Int, Int) -> Void
    /// Injected so a test can drive expiry deterministically instead of racing a
    /// real timer; defaults to `Task.sleep`. Called with the seconds until the
    /// nearest deadline.
    @ObservationIgnored let sleep: @Sendable (TimeInterval) async -> Void

    /// The pending-request core — cap, duplicate detection, first-terminal-event
    /// atomicity, deadline-wins relabel. Wrapped, never reimplemented.
    @ObservationIgnored var pending = BridgePendingRequestMap()
    /// FIFO arrival order of pending ids. `first` is the presented prompt.
    @ObservationIgnored var order: [String] = []
    /// Per-id routing/display metadata the pending-request `Entry` doesn't carry (generation
    /// for the reply, `summary` for display, the resolved local deadline for
    /// scheduling). Kept in lockstep with the map: every add/remove touches both,
    /// always gated on the map's own outcome so it can't diverge.
    @ObservationIgnored var context: [String: PromptContext] = [:]
    /// Active `{tool, target, generation}` session grants. A grant answers a
    /// matching request with no UI; it dies when its generation is superseded.
    @ObservationIgnored var sessionGrants: Set<SessionGrant> = []
    /// The generation of the most recently seen request. A different generation
    /// is a re-mint and evicts every grant that isn't from it.
    @ObservationIgnored var latestGeneration: BridgeConnectionActor.Generation?
    /// Single timer that fires at the nearest pending deadline. Rescheduled on
    /// every admit/resolution; there's at most one because expiry is a sweep of
    /// all overdue entries, not a per-id alarm.
    @ObservationIgnored var expiryTask: Task<Void, Never>?

    /// A flapping bridge must deny pending requests on every disconnect.
    /// Coalesce only the VoiceOver announcement.
    @ObservationIgnored var lastConnectionLostAnnouncedAt: Date?
    static let connectionLostAnnouncementDebounce: TimeInterval = 3
    /// After FIFO advances, ignore user decisions until this instant so a
    /// double-click cannot authorize the *next* prompt.
    @ObservationIgnored var decisionsDisarmedUntil: Date = .distantPast
    /// The prompt id the user deliberately focused via `requestFocus`. Keyboard
    /// Allow/Deny bind to this id — never the live head — so a late key cannot
    /// authorize a successor that slid into place after focus was granted.
    @ObservationIgnored var focusedPromptID: String?

    /// The id of the most recent prompt that left the stage while owning the
    /// deliberate focus grant. SwiftUI observers of `activePrompt` only learn a
    /// prompt ended AFTER `publish()` erased `focusedPromptID`, and a focus
    /// request can coalesce with a resolution into one update — so the view
    /// reads and clears this record (via `consumeFocusHandoffOwnership(of:)`)
    /// to decide whether the responder must return to the terminal. Never set
    /// for a prompt that left unfocused: such a resolution must not steal the
    /// responder from wherever the user is working.
    @ObservationIgnored var resolvedFocusedPromptID: String?

    init(
        expectedToken: String,
        expectedSession: String,
        paneTitle: @escaping @MainActor @Sendable () -> String,
        paneDescriptor: @escaping @MainActor @Sendable () -> String? = { nil },
        now: @escaping @Sendable () -> Date = Date.init,
        sendDecision: @escaping @MainActor @Sendable (BridgeEnvelope, BridgeConnectionActor.Generation) -> Void,
        announce: @escaping @MainActor @Sendable (String, NSAccessibilityPriorityLevel) -> Void = {
            TerminalAccessibilityAnnouncer.announce($0, priority: $1)
        },
        permissionEnabled: @escaping @MainActor @Sendable () -> Bool = { true },
        pendingCountChanged: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(for: .seconds(max(0, seconds)))
        }
    ) {
        self.expectedToken = expectedToken
        self.expectedSession = expectedSession
        self.paneTitle = paneTitle
        self.paneDescriptor = paneDescriptor
        self.now = now
        self.sendDecision = sendDecision
        self.announce = announce
        self.permissionEnabled = permissionEnabled
        self.pendingCountChanged = pendingCountChanged
        self.sleep = sleep
    }

    deinit {
        expiryTask?.cancel()
    }

    /// Generation/pane teardown: the connection this coordinator served is
    /// gone, so drop every pending prompt locally — no frames to a dead fd — and
    /// stop the expiry timer, without an announcement (a genuine pane close /
    /// re-mint is not a user-facing "cancelled" event the way a live connection
    /// drop is; `handleConnectionLost` owns that path). Idempotent: a second call
    /// finds an empty map and no timer. Called by the trio teardown that both the
    /// registry (genuine close) and the make-before-break rollback/break-old run.
    func teardownState() {
        expiryTask?.cancel()
        expiryTask = nil
        for entry in pending.drainAll() {
            clearBookkeeping(id: entry.id)
        }
        sessionGrants.removeAll()
        // The focus grant is intentionally not cleared here: `publish()` erases
        // it through the shared funnel, which first records the handoff for a
        // prompt leaving the stage while focused.
        publish()
    }

    // MARK: - Connection callbacks

    /// Receives all validated frames after the handshake. Only permission
    /// requests and the helper's resolution notices affect this queue.
    var frameSink: BridgeConnectionSupervisor.FrameSink {
        { [weak self] envelope, generation in
            await self?.handle(envelope, generation: generation)
        }
    }

    /// A connection a replacement just closed (or that dropped). All pendings
    /// belong to the one active connection per attach, so the identity is not
    /// needed: default-deny every pending *locally*, write nothing to the dead
    /// fd. Sequencing guarantees this runs before the replacement's own frames
    /// (the supervisor awaits this sink before the next envelope), so a fresh
    /// generation's requests are never caught in the drain.
    var connectionLostSink: BridgeConnectionSupervisor.ConnectionLostSink {
        { [weak self] _ in
            await self?.handleConnectionLost()
        }
    }

    // MARK: - Inbound frame handling

    @MainActor
    private func handle(_ envelope: BridgeEnvelope, generation: BridgeConnectionActor.Generation) {
        switch envelope.message {
        case .permissionRequest(let request):
            admit(id: envelope.id, request: request, generation: generation)
        case .permissionResolved(let resolved):
            handleHelperResolved(resolved)
        case .agentStatus, .paneRename, .handoffNotify, .permissionDecision, .browserOpenRequest, .browserOpenResult:
            // agent-status/rename/handoff are read-model frames;
            // permission-decision is app→helper and never arrives inbound.
            break
        }
    }

    private func admit(
        id: String,
        request: PermissionRequest,
        generation: BridgeConnectionActor.Generation
    ) {
        handleGenerationChange(to: generation)

        // Reply even with integrations off so the remote agent never waits
        // for a prompt the user cannot see.
        guard permissionEnabled() else {
            // Also drain any live queue admitted before the toggle:
            // leave no actionable banner after integrations are off.
            drainAllWithDenyFrames(reason: .cancelled)
            writeDecision(inReplyTo: id, decision: .deny, scope: .once, target: request.target, generation: generation)
            return
        }

        // Local authoritative deadline: min(helper's expiresAt, our 120 s clamp).
        let nowDate = now()
        let helperDeadline = Date(timeIntervalSince1970: request.expiresAt)
        let clamp = nowDate.addingTimeInterval(BridgeTunables.permissionTimeoutClamp)
        let deadline = min(helperDeadline, clamp)

        // A duplicate wire id: the legitimate pending entry is the authoritative
        // ground truth for the confused-deputy `target` check, so it stays
        // untouched. Drop the duplicate — never re-admit it and (checked before
        // the grant fast-path) never let it collect a second auto-allow.
        guard pending.peek(id: id) == nil else { return }

        // Session-grant fast-path: an exact {tool, target} + generation match
        // answers immediately with no UI — but ONLY while the request is still
        // live. A grant never overrides the deadline: a request already past its
        // deadline on arrival is fail-closed by the normal path below, never
        // auto-allowed (deadline wins, same rule the pending-request map enforces once
        // admitted). A near-miss ({tool, other-target} / {other-tool, target})
        // does not match either and falls through to the prompt.
        if deadline > nowDate,
            sessionGrants.contains(SessionGrant(tool: request.tool, target: request.target, generation: generation))
        {
            writeDecision(inReplyTo: id, decision: .allow, scope: .session, target: request.target, generation: generation)
            return
        }

        switch pending.admit(id: id, target: request.target, tool: request.tool, expiresAt: deadline) {
        case .admitted:
            context[id] = PromptContext(
                tool: request.tool,
                target: request.target,
                summary: request.summary,
                generation: generation,
                deadline: deadline
            )
            order.append(id)
            publish()
            announcePermission(
                TerminalAccessibilityAnnouncer.permissionPromptArrivedAnnouncement(
                    sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
                priority: .high
            )
            rescheduleExpiry()
        case .overflow:
            // The 5th concurrent request: immediate deny, never enqueued. The
            // helper's map can't flood ours no matter what it claims.
            writeDecision(inReplyTo: id, decision: .deny, scope: .once, target: request.target, generation: generation)
            announcePermission(
                TerminalAccessibilityAnnouncer.permissionPromptCancelledAnnouncement(
                    sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()
                ),
                priority: .medium
            )
        case .duplicate:
            // Unreachable by construction: the `pending.peek(id:) == nil` guard
            // above already returns on any repeated wire id (it has to run before
            // the session-grant fast-path so a duplicate can't collect a second
            // auto-allow), so `admit` never sees a duplicate here. Kept only for
            // switch exhaustiveness; if it ever did fire, the right move is the
            // same — leave the legitimate entry pending and drop the duplicate.
            break
        case .invalidDeadline:
            // Belt-and-suspenders fail-closed deny so a buggy admit path never
            // hangs the agent.
            writeDecision(inReplyTo: id, decision: .deny, scope: .once, target: request.target, generation: generation)
        }
    }

    /// Helper's own terminal-state notice for a request (`expired`,
    /// `agent-cancelled`, `connection-lost`, `overflow`). The helper already
    /// resolved it, so the app writes NO decision — it only tears down the UI
    /// and announces. `expired` announces as a timeout; the rest as a
    /// cancellation.
    private func handleHelperResolved(_ resolved: PermissionResolved) {
        let event: BridgePendingRequestMap.TerminalEvent
        switch resolved.reason {
        case .expired: event = .expired
        case .agentCancelled, .overflow: event = .cancelled
        case .connectionLost: event = .connectionLost
        }
        resolveLocally(id: resolved.inReplyTo, event: event, writeDenyFrame: false)
    }
}

extension BridgePermissionCoordinator {
    /// Moves focus to the active prompt — the one deliberate, user-initiated
    /// focus move (arrival never steals focus). No-ops when nothing is pending.
    /// Sets `promptFocused` (unlocking the keyboard-Allow key mappings) and
    /// announces the move so the focus change is perceivable to VoiceOver, not
    /// just sighted keyboard users.
    func requestFocus() {
        guard let id = activePrompt?.id else { return }
        focusRequestToken &+= 1
        promptFocused = true
        focusedPromptID = id
        announcePermission(
            TerminalAccessibilityAnnouncer.permissionPromptFocusedAnnouncement(sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
            priority: .medium
        )
    }

    /// The view calls this when SwiftUI's own focus state reports the banner
    /// lost keyboard focus (Tab/click back to the terminal) while the SAME
    /// prompt is still presented. Distinct from the invalidation in
    /// `publish()`, which only fires when the presented prompt itself changes.
    func clearPromptFocus() {
        promptFocused = false
        focusedPromptID = nil
    }

    func publish() {
        let oldPendingCount = (activePrompt == nil ? 0 : 1) + queuedCount
        let newPrompt: ActivePrompt?
        if let head = order.first, let ctx = context[head] {
            newPrompt = ActivePrompt(id: head, tool: ctx.tool, target: ctx.target, summary: ctx.summary)
        } else {
            newPrompt = nil
        }
        // The presented id changed (resolved, advanced, or drained) — the
        // deliberate keyboard-focus grant was scoped to THAT prompt. A newly
        // presented one (even the very next in the FIFO) has not been
        // deliberately focused yet, matching "arrival never steals focus."
        // Also arm a short decision cooldown so a double-click on Allow cannot
        // authorize the successor that just slid into the same button slot.
        if activePrompt?.id != newPrompt?.id {
            // Record the handoff before erasing the grant: observers of
            // `activePrompt` run after this, when the grant is already gone.
            if let outgoingID = activePrompt?.id, focusedPromptID == outgoingID {
                resolvedFocusedPromptID = outgoingID
            }
            promptFocused = false
            focusedPromptID = nil
            if activePrompt != nil, newPrompt != nil {
                decisionsDisarmedUntil = now().addingTimeInterval(
                    BridgeTunables.permissionDecisionArmDelay
                )
            }
        }
        // Guard the observed writes: `@Observable` invalidates on assignment
        // regardless of equality, so a queued (non-head) arrival would otherwise
        // needlessly re-render the banner even though what it shows is unchanged.
        if activePrompt != newPrompt { activePrompt = newPrompt }
        let newCount = max(0, order.count - 1)
        if queuedCount != newCount { queuedCount = newCount }
        let newPendingCount = order.count
        if oldPendingCount != newPendingCount {
            pendingCountChanged(oldPendingCount, newPendingCount)
        }
    }
}
