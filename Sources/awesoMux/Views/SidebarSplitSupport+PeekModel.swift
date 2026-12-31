import AppKit
import AwesoMuxCore
import AwesoMuxConfig
import CoreGraphics
import Foundation
import Observation

/// The collapsed-rail hover peek card, lifted out of the sidebar pane (INT-535).
///
/// Once the sidebar became an `NSHostingController` pane inside the native
/// `NSSplitView`, that pane clips its content to its own bounds, so the old
/// in-tile overlay could no longer overflow the ~60pt rail onto the terminal
/// (INT-533 regression). The card now renders as a `ContentView`-level overlay
/// *above* the split. A hovered tile publishes which session is peeked and its
/// vertical position here; `ContentView` reads it and draws the card.
///
/// `anchorY`/`tileHeight` are measured in the sidebar pane's SwiftUI `.global`
/// space. That root spans the whole window, titlebar included (the rail draws
/// behind the transparent titlebar), while the peek overlay's local space
/// starts below the titlebar — so these coordinates must NOT be used as
/// overlay positions directly. `SidebarPeekCardOverlay` converts them by
/// subtracting its own measured `.global` origin. An earlier same-origin
/// assumption here silently broke when window-chrome work changed the
/// titlebar inset and every card drifted down by titlebar height (INT-790).
/// The subtraction handles the overlay's side dynamically, but still assumes
/// this sidebar root spans the whole window: if the sidebar ever becomes
/// titlebar-inset too, the overlay would over-correct and the card would
/// float titlebar-height too high — re-derive the mapping then.
@Observable
@MainActor
final class SidebarPeekModel {
    private(set) var session: TerminalSession?
    private(set) var location: SidebarSessionLocation?
    private(set) var tint: ProjectTint?
    /// The DISPLAYED workspace title for the card header. Stored separately from
    /// `session` because the snapshot above is only as fresh as the last `groups`
    /// publish, while `show`/`refresh` are also driven by the live-title channel
    /// (issue #311) — the header used to read `session.title` and named the
    /// workspace by a title the rail beside it had already stopped showing.
    private(set) var workspaceTitle: String = ""
    /// Pre-walked per-pane rows for the multi-pane card (INT-538). Rebuilt in
    /// `show`/`refresh` so a pane added/closed or a per-pane state change while
    /// hovering repaints. Empty for a single-pane workspace (card shows the
    /// summary instead).
    private(set) var paneItems: [PanePeekItem] = []

    /// Group-roster peek state — mutually exclusive with `session` above.
    /// `showGroup` clears `session`/`location`/`paneItems`; `show` clears
    /// these. Only one card (session or group) is ever displayed.
    private(set) var group: SessionGroup?
    private(set) var groupSessionItems: [SessionPeekItem] = []

    private(set) var anchorY: CGFloat = 0
    private(set) var tileHeight: CGFloat = 0
    /// The hovered row's right edge in the split's `.global` space. The card's
    /// leading edge anchors just past this, so it floats right of the rail when
    /// collapsed AND right of the full-width row when expanded — one anchor,
    /// both modes (INT-538 expanded support).
    private(set) var anchorX: CGFloat = 0
    private(set) var peekDirection: SidebarPeekDirection = .right
    @ObservationIgnored private var anchorFrame: CGRect = .zero

    /// Routes a pane-row click up to `ContentView` (select workspace + focus
    /// pane + acknowledge). Set once when the overlay is installed — the same
    /// shape as `SidebarSplitProxy.setWidth` — so hover churn doesn't re-thread
    /// it. Takes the session ID so the handler doesn't depend on `session` still
    /// being the same one by the time the click lands.
    @ObservationIgnored var onSelectPane: ((TerminalSession.ID, TerminalPane.ID) -> Void)?

    /// Routes a group-roster row click up to `ContentView` (select
    /// workspace + focus its active pane). Set once when the overlay is
    /// installed, same shape as `onSelectPane`. Carries the invoking group's
    /// ID too — a VoiceOver "Jump to X" action can fire for a DIFFERENT
    /// group than whichever peek happens to be showing (e.g. group A's card
    /// is still open inside its hide grace when a VoiceOver action fires for
    /// group B), so the handler must target the group the action actually
    /// came from, not `group?.id` read off the model at call time.
    @ObservationIgnored var onSelectGroupSession: ((SessionGroup.ID, TerminalSession.ID) -> Void)?

    /// Offered only by the peek card's genuinely-empty state, where the card
    /// would otherwise be a dead end. Carries the group id for the same reason
    /// `onSelectGroupSession` does — the card may already have handed off.
    @ObservationIgnored var onNewSessionInGroup: ((SessionGroup.ID) -> Void)?

    /// Publishes interactive-card pointer ownership to the hidden-sidebar
    /// presentation model, including explicit removals that may not emit a
    /// matching SwiftUI hover-exit callback.
    @ObservationIgnored var onPointerChanged: ((Bool) -> Void)?

    /// True while the pointer rests over the (hittable) multi-pane card. Gates
    /// the graced hide so the card can't vanish under a cursor reaching for a
    /// row. `@ObservationIgnored` — it drives the hide timer, not the
    /// rendered card, so it must not invalidate the overlay.
    @ObservationIgnored private var isPointerOverCard = false
    /// INVARIANT: every method that mutates `session` (`show`/`hide`) and every
    /// pointer-transition entry point cancels this task *before* changing state.
    /// That cancel is the whole safety mechanism — it's why a stale grace fire
    /// can't hide a card a newer `show` just put up. The task closes over the
    /// schedule-time `id` and `hide(for:)` re-guards on it, so even a missed
    /// cancel no-ops against a different session rather than hiding the wrong
    /// card. `refresh` deliberately does NOT cancel: a content refresh while the
    /// pointer is mid-gap should not extend the grace (the pointer is leaving).
    @ObservationIgnored private var hideGraceTask: Task<Void, Never>?
    /// Seam for the grace wait (INT-557): tests inject a controllable gate so
    /// the 220ms grace "elapses" on command instead of racing real wall-clock
    /// sleeps under parallel test scheduling. Production uses the real sleep.
    @ObservationIgnored private let waitForHideGrace: @Sendable (Duration) async -> Void

    init(sleep: @Sendable @escaping (Duration) async -> Void = { try? await ContinuousClock().sleep(for: $0) }) {
        self.waitForHideGrace = sleep
    }

    func show(
        session: TerminalSession,
        location: SidebarSessionLocation,
        tint: ProjectTint,
        frame: CGRect,
        position: AppearanceConfig.SidebarPosition = .left,
        liveTitles: LiveTitles = .unavailable
    ) {
        hideGraceTask?.cancel()
        hideGraceTask = nil
        // Reset the pointer flag on takeover: if tile B's `show` wins before the
        // old card A's `onHover(false)` lands, A's late false event no-ops on the
        // session-id guard and would otherwise leave `isPointerOverCard == true`
        // stuck — permanently blocking B's `requestHide` at the `!isPointerOverCard`
        // gate, stranding B's card open.
        setPointerOverCardState(false)
        group = nil
        groupSessionItems = []
        self.session = session
        self.location = location
        self.tint = tint
        self.workspaceTitle = liveTitles.workspaceTitle(for: session)
        self.paneItems = PanePeekItem.items(for: session, liveTitles: liveTitles)
        anchorY = frame.minY
        tileHeight = frame.height
        updateAnchor(frame: frame, position: position)
    }

    /// Keep the card tracking its tile as the rail scrolls or resizes. No-op
    /// unless the given tile currently owns the peek, so a non-hovered tile's
    /// geometry churn can't yank the card.
    func updateFrame(
        for id: TerminalSession.ID,
        frame: CGRect,
        position: AppearanceConfig.SidebarPosition = .left
    ) {
        guard session?.id == id else { return }
        anchorY = frame.minY
        tileHeight = frame.height
        updateAnchor(frame: frame, position: position)
    }

    /// Refresh the displayed content if this tile owns the peek. The model holds
    /// a session *snapshot*, so without this a title/cwd/agent-state change while
    /// hovering would leave the card stale (the old in-tile card re-rendered with
    /// the row). Id-guarded like the others.
    /// `liveTitles` carries the displayed titles: a display-only OSC title
    /// write never moves `peekRefreshKey` (it doesn't publish `groups`), so the
    /// hovering tile refreshes on the channel instead (issue #311).
    func refresh(
        session: TerminalSession,
        location: SidebarSessionLocation,
        tint: ProjectTint,
        liveTitles: LiveTitles = .unavailable
    ) {
        guard self.session?.id == session.id else { return }
        self.session = session
        self.location = location
        self.tint = tint
        self.workspaceTitle = liveTitles.workspaceTitle(for: session)
        self.paneItems = PanePeekItem.items(for: session, liveTitles: liveTitles)
    }

    /// Clear only if this tile owns the peek — guards the hover hand-off
    /// (entering tile's `show` can land before the leaving tile's `hide`).
    func hide(for id: TerminalSession.ID) {
        guard session?.id == id else { return }
        hideGraceTask?.cancel()
        hideGraceTask = nil
        setPointerOverCardState(false)
        session = nil
        location = nil
        tint = nil
        workspaceTitle = ""
        paneItems = []
    }

    /// The pointer entered (`over == true`) or left the hittable multi-pane
    /// card. Entering cancels a pending graced hide so the card persists while
    /// the user reaches for a row; leaving requests a graced hide.
    func setPointerOverCard(_ over: Bool, for id: TerminalSession.ID) {
        guard session?.id == id else { return }
        setPointerOverCardState(over)
        if over {
            hideGraceTask?.cancel()
            hideGraceTask = nil
        } else {
            requestHide(for: id)
        }
    }

    /// Hide after a short grace covering the tile→card pointer gap. The card is
    /// offset right of the rail, so while crossing the gap the pointer is over
    /// neither tile nor card; an immediate hide there would dismiss the card
    /// mid-reach. If the pointer lands on the card during the grace,
    /// `setPointerOverCard(true:)` cancels this.
    func requestHide(for id: TerminalSession.ID) {
        guard session?.id == id else { return }
        hideGraceTask?.cancel()
        // `waitForHideGrace` captured by value, self stays weak and unwraps only after the
        // wait — the pending grace must not extend the model's lifetime.
        hideGraceTask = Task { @MainActor [weak self, waitForHideGrace] in
            await waitForHideGrace(.milliseconds(220))
            guard !Task.isCancelled, let self, !self.isPointerOverCard else { return }
            self.hide(for: id)
        }
    }

    func showGroup(
        group: SessionGroup,
        tint: ProjectTint,
        sessions: [TerminalSession],
        activeSessionID: TerminalSession.ID?,
        titles: [TerminalSession.ID: String] = [:],
        frame: CGRect,
        position: AppearanceConfig.SidebarPosition = .left
    ) {
        hideGraceTask?.cancel()
        hideGraceTask = nil
        setPointerOverCardState(false)
        session = nil
        location = nil
        workspaceTitle = ""
        paneItems = []
        self.group = group
        self.tint = tint
        groupSessionItems = SessionPeekItem.items(
            for: sessions,
            activeSessionID: activeSessionID,
            titles: titles
        )
        anchorY = frame.minY
        tileHeight = frame.height
        updateAnchor(frame: frame, position: position)
    }

    /// Keep the card tracking its header as the rail scrolls or resizes.
    /// No-op unless the given group currently owns the peek.
    func updateGroupFrame(
        for id: SessionGroup.ID,
        frame: CGRect,
        position: AppearanceConfig.SidebarPosition = .left
    ) {
        guard group?.id == id else { return }
        anchorY = frame.minY
        tileHeight = frame.height
        updateAnchor(frame: frame, position: position)
    }

    func hideAll() {
        hideGraceTask?.cancel()
        hideGraceTask = nil
        setPointerOverCardState(false)
        session = nil
        location = nil
        group = nil
        tint = nil
        workspaceTitle = ""
        paneItems = []
        groupSessionItems = []
    }

    func updatePosition(_ position: AppearanceConfig.SidebarPosition) {
        updateAnchor(frame: anchorFrame, position: position)
    }

    private func updateAnchor(frame: CGRect, position: AppearanceConfig.SidebarPosition) {
        anchorFrame = frame
        let policy = SidebarPresentationLayoutPolicy(position: position)
        peekDirection = policy.peekDirection
        anchorX = position == .left ? frame.maxX : frame.minX
    }

    /// Refresh the displayed content if this group owns the peek — same
    /// staleness problem `refresh(session:...)` solves one level down.
    func refreshGroup(
        group: SessionGroup,
        tint: ProjectTint,
        sessions: [TerminalSession],
        activeSessionID: TerminalSession.ID?,
        titles: [TerminalSession.ID: String] = [:]
    ) {
        guard self.group?.id == group.id else { return }
        self.group = group
        self.tint = tint
        groupSessionItems = SessionPeekItem.items(
            for: sessions,
            activeSessionID: activeSessionID,
            titles: titles
        )
    }

    /// Clear only if this group owns the peek — guards the hover hand-off,
    /// same as `hide(for:)`.
    func hideGroup(for id: SessionGroup.ID) {
        guard group?.id == id else { return }
        hideGraceTask?.cancel()
        hideGraceTask = nil
        setPointerOverCardState(false)
        group = nil
        tint = nil
        groupSessionItems = []
    }

    /// Pointer entered/left the hittable group-roster card — same grace
    /// cancel/request shape as `setPointerOverCard(_:for:)`.
    func setPointerOverGroupCard(_ over: Bool, for id: SessionGroup.ID) {
        guard group?.id == id else { return }
        setPointerOverCardState(over)
        if over {
            hideGraceTask?.cancel()
            hideGraceTask = nil
        } else {
            requestHideGroup(for: id)
        }
    }

    /// Hide after the same short grace `requestHide(for:)` uses, covering
    /// the header→card pointer gap.
    func requestHideGroup(for id: SessionGroup.ID) {
        guard group?.id == id else { return }
        hideGraceTask?.cancel()
        hideGraceTask = Task { @MainActor [weak self, waitForHideGrace] in
            await waitForHideGrace(.milliseconds(220))
            guard !Task.isCancelled, let self, !self.isPointerOverCard else { return }
            self.hideGroup(for: id)
        }
    }

    private func setPointerOverCardState(_ over: Bool) {
        guard over != isPointerOverCard else { return }
        isPointerOverCard = over
        onPointerChanged?(over)
    }
}
