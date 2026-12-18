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
    /// True only while the user has deliberately focused the presented prompt
    /// via `requestFocus()` (the `focusPermissionPrompt` palette command) AND
    /// that same prompt is still the one presented. Gates the keyboard-Allow
    /// mappings in `BridgePermissionPromptKey` (USER RULING, INT-698
    /// addendum) — independently of SwiftUI's own `@FocusState`, which this
    /// coordinator has no guarantee resets cleanly across the banner's
    /// disappear/reappear cycle between prompts (repo memory: stale
    /// transient state kept alive by a widened gate). Narrowest-correct
    /// clearing, in two places: `publish()` clears it the instant the
    /// presented id changes for ANY reason (resolve, advance, teardown,
    /// connection loss, generation change all funnel through it), and
    /// `clearPromptFocus()` clears it when the SAME prompt is still presented
    /// but SwiftUI focus itself moved back to the terminal.
    private(set) var promptFocused: Bool = false

    // MARK: - Injected collaborators / bookkeeping (not observed)

    @ObservationIgnored private let expectedToken: String
    @ObservationIgnored private let expectedSession: String
    @ObservationIgnored private let paneTitle: @MainActor @Sendable () -> String
    @ObservationIgnored private let paneDescriptor: @MainActor @Sendable () -> String?
    @ObservationIgnored private let now: @Sendable () -> Date
    /// Fire-and-forget decision write. Synchronous by design so a write stays
    /// inside this MainActor's atomic section (the async hop into the connection
    /// actor lives in the production closure, not here). Generation-tagged per connection.
    @ObservationIgnored private let sendDecision:
        @MainActor @Sendable (BridgeEnvelope, BridgeConnectionActor.Generation) -> Void
    @ObservationIgnored private let announce:
        @MainActor @Sendable (String, NSAccessibilityPriorityLevel) -> Void
    /// Consent can change after attach. Recheck it for each request and
    /// before allowing a prompt that was already visible when consent changed.
    @ObservationIgnored private let permissionEnabled: @MainActor @Sendable () -> Bool
    @ObservationIgnored private let pendingCountChanged: @MainActor @Sendable (Int, Int) -> Void
    /// Injected so a test can drive expiry deterministically instead of racing a
    /// real timer; defaults to `Task.sleep`. Called with the seconds until the
    /// nearest deadline.
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async -> Void

    /// The pending-request core — cap, duplicate detection, first-terminal-event
    /// atomicity, deadline-wins relabel. Wrapped, never reimplemented.
    @ObservationIgnored private var pending = BridgePendingRequestMap()
    /// FIFO arrival order of pending ids. `first` is the presented prompt.
    @ObservationIgnored private var order: [String] = []
    /// Per-id routing/display metadata the pending-request `Entry` doesn't carry (generation
    /// for the reply, `summary` for display, the resolved local deadline for
    /// scheduling). Kept in lockstep with the map: every add/remove touches both,
    /// always gated on the map's own outcome so it can't diverge.
    @ObservationIgnored private var context: [String: PromptContext] = [:]
    /// Active `{tool, target, generation}` session grants. A grant answers a
    /// matching request with no UI; it dies when its generation is superseded.
    @ObservationIgnored private var sessionGrants: Set<SessionGrant> = []
    /// The generation of the most recently seen request. A different generation
    /// is a re-mint and evicts every grant that isn't from it.
    @ObservationIgnored private var latestGeneration: BridgeConnectionActor.Generation?
    /// Single timer that fires at the nearest pending deadline. Rescheduled on
    /// every admit/resolution; there's at most one because expiry is a sweep of
    /// all overdue entries, not a per-id alarm.
    @ObservationIgnored private var expiryTask: Task<Void, Never>?

    /// A flapping bridge must deny pending requests on every disconnect.
    /// Coalesce only the VoiceOver announcement.
    @ObservationIgnored private var lastConnectionLostAnnouncedAt: Date?
    private static let connectionLostAnnouncementDebounce: TimeInterval = 3
    /// After FIFO advances, ignore user decisions until this instant so a
    /// double-click cannot authorize the *next* prompt.
    @ObservationIgnored private var decisionsDisarmedUntil: Date = .distantPast
    /// The prompt id the user deliberately focused via `requestFocus`. Keyboard
    /// Allow/Deny bind to this id — never the live head — so a late key cannot
    /// authorize a successor that slid into place after focus was granted.
    @ObservationIgnored private var focusedPromptID: String?

    /// The id of the most recent prompt that left the stage while owning the
    /// deliberate focus grant. SwiftUI observers of `activePrompt` only learn a
    /// prompt ended AFTER `publish()` erased `focusedPromptID`, and a focus
    /// request can coalesce with a resolution into one update — so the view
    /// reads and clears this record (via `consumeFocusHandoffOwnership(of:)`)
    /// to decide whether the responder must return to the terminal. Never set
    /// for a prompt that left unfocused: such a resolution must not steal the
    /// responder from wherever the user is working.
    @ObservationIgnored private var resolvedFocusedPromptID: String?

    init(
        expectedToken: String,
        expectedSession: String,
        paneTitle: @escaping @MainActor @Sendable () -> String,
        paneDescriptor: @escaping @MainActor @Sendable () -> String? = { nil },
        now: @escaping @Sendable () -> Date = Date.init,
        sendDecision: @escaping @MainActor @Sendable (BridgeEnvelope, BridgeConnectionActor.Generation) -> Void,
        announce: @escaping @MainActor @Sendable (String, NSAccessibilityPriorityLevel) -> Void
            = { TerminalAccessibilityAnnouncer.announce($0, priority: $1) },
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
           sessionGrants.contains(SessionGrant(tool: request.tool, target: request.target, generation: generation)) {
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
                TerminalAccessibilityAnnouncer.permissionPromptArrivedAnnouncement(sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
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
    private func drainAllWithDenyFrames(reason: BridgePendingRequestMap.TerminalEvent) {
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
                TerminalAccessibilityAnnouncer.permissionPromptTimedOutAnnouncement(sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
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

    /// Queued requests expire at their deadline even before presentation.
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
                TerminalAccessibilityAnnouncer.permissionPromptTimedOutAnnouncement(sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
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
            let debounced = lastConnectionLostAnnouncedAt.map {
                nowDate.timeIntervalSince($0) < Self.connectionLostAnnouncementDebounce
            } ?? false
            if !debounced {
                lastConnectionLostAnnouncedAt = nowDate
                announcePermission(
                    TerminalAccessibilityAnnouncer.permissionPromptCancelledAnnouncement(sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
                    priority: .medium
                )
            }
        }
        // No FIFO advancement to announce — everything drained.
        expiryTask?.cancel()
        expiryTask = nil
        publish()
    }

    // MARK: - Shared resolution / publishing

    /// Resolves an id with a helper-driven terminal event (no decision from the
    /// app). `writeDenyFrame` is false for helper-resolved notices (the helper
    /// already resolved it).
    private func resolveLocally(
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
                TerminalAccessibilityAnnouncer.permissionPromptTimedOutAnnouncement(sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
                priority: .medium
            )
        case .cancelled, .connectionLost, .decisionApplied:
            announcePermission(
                TerminalAccessibilityAnnouncer.permissionPromptCancelledAnnouncement(sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
                priority: .medium
            )
        }
        finishResolution(previousHead: previousHead)
    }

    /// After any removal: republish, announce a FIFO advancement if the head
    /// changed to a still-pending prompt, and reschedule the timer.
    private func finishResolution(previousHead: String?) {
        publish()
        if let newHead = order.first, newHead != previousHead {
            announcePermission(
                TerminalAccessibilityAnnouncer.permissionPromptAdvancedAnnouncement(sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
                priority: .medium
            )
        }
        rescheduleExpiry()
    }

    private func clearBookkeeping(id: String) {
        order.removeAll { $0 == id }
        context[id] = nil
    }

    private func publish() {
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
    private func handleGenerationChange(to generation: BridgeConnectionActor.Generation) {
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
                TerminalAccessibilityAnnouncer.permissionPromptCancelledAnnouncement(sessionTitle: paneTitle(), paneDescriptor: paneDescriptor()),
                priority: .medium
            )
            finishResolution(previousHead: previousHead)
        }
        latestGeneration = generation
    }

    private func rescheduleExpiry() {
        expiryTask?.cancel()
        expiryTask = nil
        guard let nearest = context.values.map(\.deadline).min() else { return }
        let delay = nearest.timeIntervalSince(now())
        // `Task {}` inherits this MainActor isolation, so `sleep` suspends on the
        // main actor and `processExpirations()` runs same-actor (no hop) — which
        // is exactly the serialization the one-authoritative-instance rule wants.
        expiryTask = Task { [weak self, sleep] in
            await sleep(delay)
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

    private func writeDecision(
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

    private func announcePermission(_ message: String, priority: NSAccessibilityPriorityLevel) {
        announce(message, priority)
    }

    // MARK: - Supporting value types

    private struct PromptContext {
        let tool: String
        let target: String
        let summary: String?
        let generation: BridgeConnectionActor.Generation
        let deadline: Date
    }

    /// Exact-pair-plus-generation grant key. `Hashable` on all three fields, so a
    /// near-miss on tool or target — or a stale generation — simply doesn't match.
    private struct SessionGrant: Hashable {
        let tool: String
        let target: String
        let generation: BridgeConnectionActor.Generation
    }
}
