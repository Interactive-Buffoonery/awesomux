import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import GhosttyKit
import os

/// AppKit bridge for one libghostty surface.
///
/// Keep this as one bridge type with focused extensions for surface lifecycle,
/// input, terminal events, process-exit handling, and text input. Three focused
/// state holders store lifecycle, terminal-event, and input state while unsafe
/// native storage remains exclusively on this view.
final class GhosttySurfaceNSView: NSView {
    static let terminalDiagnosticsLogger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "TerminalDiagnostics"
    )
    static let terminalDiagnosticsEnabled =
        TerminalDiagnosticsConfiguration.isEnabled()
    /// Backstop re-check cadence while waiting for the cold-launch width to
    /// settle. Layout changes already re-drive scheduling through the size path;
    /// this timer covers the "width went quiet — now confirm it held" gap that
    /// no further layout event would surface. See `ColdStartSurfaceCreationPolicy`.
    ///
    /// Kept below `ColdStartSurfaceCreationPolicy.widthStabilityInterval` (0.1s)
    /// so a width that goes quiet is confirmed settled on the first poll after the
    /// stability window closes, not the second — otherwise a quiet settle pays up
    /// to two poll intervals of latency.
    static let coldStartCreationPollInterval: TimeInterval = 0.05

    let runtime: GhosttyRuntime
    let lifecycleState = GhosttySurfaceLifecycleState()
    let terminalEventState = GhosttySurfaceTerminalEventState()
    let inputState = GhosttySurfaceInputState()
    weak var scrollContainer: GhosttySurfaceContainerView?
    var sessionStore: SessionStore
    var session: TerminalSession
    var sessionID: TerminalSession.ID
    var pane: TerminalPane
    var paneID: TerminalPane.ID
    var remoteMarkdownFetchProgressIndicator: NSProgressIndicator?
    var enabledAgentRuntimeFileDropSources: Set<AgentRuntimeSource>
    var localPermissionLaunchEnvironment: AgentRuntimeEnvironment?
    var localPermissionPresentationEligible = false
    /// Whether a text-detected `grok` session may adopt the Grok agent kind (and
    /// thus its sidebar icon). The same setting gates Grok runtime events.
    /// Refreshed from settings on every `update(…)`, like the sources set above.
    var grokIconEnabled: Bool
    let searchState = SurfaceSearchState()
    var searchNeedleWorkItem: DispatchWorkItem?
    var scrollbackDumpWorkItem: DispatchWorkItem?
    var widestObservedScrollbackColumns = UInt64.zero
    /// Dedupes `performSearchBinding` so a needle set programmatically
    /// (e.g. `search_selection`) and then echoed by the field's own
    /// `onChange` doesn't issue the same `search:<needle>` binding twice.
    var lastSearchedNeedle: String?
    /// One-shot per issued search: SEARCH_TOTAL fires repeatedly as the
    /// history scan feeds, and a second positive total arriving before the
    /// first SEARCH_SELECTED returns must not navigate twice (which would
    /// land on match 2 instead of match 1).
    var didAutoSelectCurrentSearch = false
    var commandExitCache = CommandExitCache()
    /// Test seam for the dead-process last-pane close path. Fires after
    /// workspace teardown; `Bool` is `exitedWithError`. Override in tests only.
    var announceWorkspaceClosedAfterProcessExit: (Bool) -> Void = {
        TerminalAccessibilityAnnouncer.announceWorkspaceClosedAfterProcessExit(
            exitedWithError: $0
        )
    }
    var shellCommandFinishedIdleLatched = false
    static let pendingSSHForegroundProbeLimit = 8
    var remainingSSHForegroundProbes = 0
    /// Pending-target identity the probe budget was last replenished for.
    var pendingSSHForegroundProbeTarget: String?
    var terminalPromptObserved = false
    private var accessibilityFocusRequested = false
    /// Owns command-bridge lifecycle state + sequencing; this view is the thin
    /// AppKit/libghostty adapter it enacts against (see ``CommandBridgeEnactor``).
    /// Lazy so `self` is fully initialized before the enactor captures it.
    lazy var commandBridgeEnactor = CommandBridgeEnactor(host: self)
    /// Forwarders for values the exit-supervision and heal paths poke directly. The enactor
    /// owns the state; these keep the runtime (`GhosttyRuntime.discardSurface`)
    /// and the existing view tests reading through the same names.
    var commandBridgeSessionID: TerminalSessionID? {
        get { commandBridgeEnactor.sessionID }
        set { commandBridgeEnactor.sessionID = newValue }
    }
    var commandBridgeErrorLatched: Bool {
        commandBridgeEnactor.errorLatched
    }
    var commandBridgeStatusWatcher: AmxStatusFileWatcher? {
        commandBridgeEnactor.statusWatcher
    }
    var ignoresProcessExitAfterCommandBridgeHeal: Bool {
        get { commandBridgeEnactor.ignoresProcessExitAfterHeal }
        set { commandBridgeEnactor.ignoresProcessExitAfterHeal = newValue }
    }
    var commandBridgeRecoveryRecord: CommandBridgeRecoveryRecord? {
        commandBridgeEnactor.recoveryRecord
    }
    var cellSize: NSSize = .zero
    var scrollbar: SurfaceScrollbar?

    /// Debounces the `.selectedTextChanged` VoiceOver announcement so a drag
    /// selection posts one announcement once it settles, not one per
    /// intermediate `GHOSTTY_ACTION_SELECTION_CHANGED` tick. Mirrors
    /// Ghostty's `accessibilitySelectionCancellable`
    /// (`SurfaceView_AppKit.swift:79-80,292-300`) but as a `DispatchWorkItem`
    /// instead of a Combine debounce — awesoMux doesn't otherwise depend on
    /// Combine in this directory, and the existing
    /// cancel-then-reschedule-`DispatchWorkItem` pattern already used for the
    /// enactor's `budgetRefillWorkItem` covers the same "debounce on the main
    /// queue" need without adding it.
    var accessibilitySelectionChangeWorkItem: DispatchWorkItem?

    static let progressReportExpiryInterval: DispatchTimeInterval = .seconds(15)
    static let searchNeedleDebounceInterval: DispatchTimeInterval = .milliseconds(300)

    /// ~10 writes/sec ceiling for progress-report store writes. See
    /// `ObservableStoreWriteThrottle`'s doc comment for why the reducer's
    /// existing no-op guard doesn't already cover this.
    static let progressReportStoreWriteMinInterval: TimeInterval = 0.1

    /// Agent TUIs animate OSC titles many times per second. Four observable
    /// title writes per pane per second keeps the sidebar responsive without
    /// rebuilding its full projection for every animation frame.
    ///
    /// Raising this also slows remote-host detection: `PaneLayoutReducer`
    /// derives `remoteHost` and consumes `pendingRemoteSSHTarget` from the
    /// same write. Keep it below `SessionPersistence.debounceInterval` so a
    /// deferred title still reaches a snapshot.
    static let terminalTitleStoreWriteMinInterval: TimeInterval = 0.25

    var terminalAccessibilityScreenContentsCache = GhosttyScreenContentsCache()

    // Native callbacks can precede their MainActor UI updates. Keep click
    // routing synchronized without touching AppKit under Ghostty's lock.
    nonisolated let nativeMouseLink = OSAllocatedUnfairLock(initialState: GhosttyNativeLinkState())

    var currentMouseSurfaceIdentity: UInt64? {
        surface == nil ? nil : lifecycleState.mouseSurfaceIncarnationID
    }

    /// Single unsafe storage slot for the libghostty surface handle.
    ///
    /// ARC may drop the last strong reference from nonisolated `deinit`, so the
    /// storage stays `nonisolated(unsafe)`. Route all other reads and writes
    /// through the MainActor-isolated `surface` accessor.
    nonisolated(unsafe) private var unsafeSurface: ghostty_surface_t?

    /// MainActor-isolated gateway for the libghostty surface handle.
    ///
    /// Intended touch-site files are `GhosttySurfaceNSView`,
    /// `GhosttySurfaceLifecycle`, `GhosttySurfaceTerminalEvents`,
    /// `GhosttySurfaceInputBridge`, and `GhosttySurfaceTextInputClient`.
    ///
    /// The pointer is single-owned here: `disposeNativeSurface()` must clear it
    /// before `ghostty_surface_free`, because freeing also releases the single
    /// `passRetained` userdata ref.
    @MainActor
    var surface: ghostty_surface_t? {
        get { unsafeSurface }
        set {
            if unsafeSurface != newValue {
                terminalEventState.lastAcceptedAttentionCue = nil
                terminalEventState.lastDetectedVisibleText = ""
            }
            unsafeSurface = newValue
        }
    }
    var contentSize: NSSize {
        get { lifecycleState.contentSizeBacking ?? frame.size }
        set { lifecycleState.contentSizeBacking = newValue }
    }
    var hasNativeSurface: Bool {
        surface != nil
    }
    var isColdStartSurfacePhase: Bool {
        // Every pane mounted before any surface spawns is still seeing a
        // placeholder cold-launch width; defer its spawn until the width
        // settles. Once any surface exists the layout is settled and later
        // panes spawn immediately. See `ColdStartSurfaceCreationPolicy`.
        runtime.isColdStartSurfacePhase()
    }

    override var acceptsFirstResponder: Bool {
        // A reconnect overlay covers this disposed surface. Reject focus at
        // the AppKit boundary so every responder path honors the overlay.
        pane.remoteReconnect == nil
    }

    // The panel chrome is movable-by-background; terminal drags are selection
    // and mouse reporting, never window moves.
    override var mouseDownCanMoveWindow: Bool { false }

    init(
        runtime: GhosttyRuntime,
        sessionStore: SessionStore,
        session: TerminalSession,
        pane: TerminalPane,
        enabledAgentRuntimeFileDropSources: Set<AgentRuntimeSource>,
        grokIconEnabled: Bool
    ) {
        self.runtime = runtime
        self.sessionStore = sessionStore
        self.session = session
        self.sessionID = session.id
        self.pane = pane
        self.paneID = pane.id
        self.enabledAgentRuntimeFileDropSources = enabledAgentRuntimeFileDropSources
        self.grokIconEnabled = grokIconEnabled
        // Match libghostty's embedded-apprt default Surface.size (800x600 px)
        // for the AppKit birth frame until the scroll-view wrapper publishes
        // the first real content size. The native surface is created later.
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))

        wantsLayer = true
        applyTerminalBackstopBackgroundColor()
        layer?.needsDisplayOnBoundsChange = true
        setAccessibilityElement(true)

        logSurfaceGeometryDiagnostics(event: "surface-view-init")

        // The native libghostty surface is created after the scroll wrapper
        // publishes its mounted content size. Creating here would spawn the
        // shell against the embedded runtime's 800x600 placeholder before the
        // pane has a chance to report the real terminal geometry.

        GhosttySurfaceMouseFocusMonitor.shared.start()

        // Accept files/text/URLs dragged in from Finder, Safari, etc. See
        // GhosttySurfaceDragAndDrop.swift for the NSDraggingDestination
        // conformance this registration enables.
        registerForDraggedTypes(Array(Self.dropTypes))
        RemoteMarkdownFetchProgressCoordinator.shared.registerSurface(
            self,
            sessionID: session.id,
            paneID: pane.id
        )
    }

    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        MainActor.assumeIsolated {
            RemoteMarkdownFetchProgressCoordinator.shared.unregisterSurface(self)
            lifecycleState.pendingSurfaceCreationWorkItem?.cancel()
            lifecycleState.pendingSurfaceCreationWorkItem = nil
            lifecycleState.remoteHandoffTask?.cancel()
            lifecycleState.remoteHandoffTask = nil
            invalidateBridgePreflight()
            NotificationCenter.default.removeObserver(self)
            NSWorkspace.shared.notificationCenter.removeObserver(self)
            disposeNativeSurface(resetHostedLayer: false)
        }
    }

    func clearAccessibilityFocusRequest() {
        accessibilityFocusRequested = false
    }

    func updateReconnectAccessibility(for pane: TerminalPane) {
        // While the reconnect overlay covers this pane the native surface is
        // disposed — exclude it from the accessibility tree so VoiceOver doesn't
        // land on a zombie "Terminal content area" stop under the overlay;
        // restore when the overlay clears. Driven from `update` (which re-runs
        // whenever `remoteReconnect` changes, same as the overlay gate) so latch,
        // reconnect, re-latch, and heal are all covered by one seam.
        // Change-guarded to keep the re-render hot path free of
        // redundant AppKit writes.
        let shouldBeAccessibilityElement = pane.remoteReconnect == nil
        if !shouldBeAccessibilityElement {
            accessibilityFocusRequested = false
        }
        if isAccessibilityElement() != shouldBeAccessibilityElement {
            setAccessibilityElement(shouldBeAccessibilityElement)
        }
    }

    /// The pane's CURRENT title. `pane` is refreshed only by `updateNSView`,
    /// which a display-only OSC title write deliberately no longer triggers
    /// — so every spoken label below reads the live channel
    /// instead, or VoiceOver would announce the title as of the last unrelated
    /// store publish. Accessibility reads are pull-based, so this costs
    /// nothing until assistive tech actually asks.
    ///
    /// Not `private`: `GhosttyClipboardBridge` names the pane in the OSC 52
    /// clipboard-read permission prompt, and a prompt that names a title the
    /// user can no longer see on screen is a prompt they cannot judge.
    var liveTitle: String {
        TerminalPaneLiveTitleResolver.title(
            for: pane,
            from: sessionStore.liveTitleBox(for: sessionID)
        )
    }

    func accessibilityPaneLabel(isActive: Bool) -> String {
        let activePrefix = isActive ? "Active " : ""
        // The title is set from OSC 0/2 by the child process — sanitize it the
        // same way the formatter sanitizes the cwd, so a hostile title can't
        // fragment the spoken label with control bytes.
        let title = TerminalAccessibilityPathFormatter.sanitizedForSpeech(liveTitle)
        let path = TerminalAccessibilityPathFormatter.format(pane.workingDirectory)
        guard !path.isEmpty else {
            return "\(activePrefix)terminal pane, \(title)"
        }
        return "\(activePrefix)terminal pane, \(title), \(path)"
    }

    // Shown in the OSC 52 clipboard-write confirmation so the user can tell
    // WHICH pane asked to overwrite the clipboard — important when several
    // panes are open and one fires in the background. Prefer human-recognizable
    // identifiers (workspace title, working directory) over the raw UUID, which
    // means nothing to a person; the short id is a last-resort disambiguator.
    // The result is sanitized + truncated downstream before it reaches the alert.
    var clipboardWriteSourceDescription: String {
        let workspace =
            session.isTitleUserEdited && !session.title.isEmpty
            ? session.title
            : "workspace \(String(self.sessionID.uuidString.prefix(8)))"

        let location: String
        if !pane.workingDirectory.isEmpty {
            location = pane.workingDirectory
        } else if !liveTitle.isEmpty {
            location = liveTitle
        } else {
            location = "pane \(String(self.paneID.uuidString.prefix(8)))"
        }

        return "\(workspace) — \(location)"
    }

    override func accessibilityLabel() -> String? {
        "Terminal output, \(TerminalAccessibilityPathFormatter.sanitizedForSpeech(liveTitle))"
    }

    override func setAccessibilityFocused(_ accessibilityFocused: Bool) {
        if accessibilityFocused {
            guard isAccessibilityElement(),
                let window,
                window.isVisible,
                window.isKeyWindow
            else {
                accessibilityFocusRequested = false
                return
            }
        }
        if !accessibilityFocused { cancelAccessibilityOutputAnnouncement() }
        accessibilityFocusRequested = accessibilityFocused
        if accessibilityFocused {
            NSAccessibility.post(element: self, notification: .focusedUIElementChanged)
        }
    }

    override func isAccessibilityFocused() -> Bool {
        accessibilityFocusRequested
    }
}

extension GhosttySurfaceNSView: RemoteMarkdownFetchProgressSurfacePresenting {}
