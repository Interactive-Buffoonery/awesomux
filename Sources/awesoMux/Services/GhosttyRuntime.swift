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

@MainActor
@Observable
final class GhosttyRuntime {
    let scrollbackReadCoordinator = ScrollbackReadCoordinator()
    let paneDragCoordinator = PaneDragCoordinator()

    /// Dismissible runtime chrome; never restore a notice from a prior app launch.
    enum RestartKind { case freshShell, unmanaged }

    struct SessionRestartNotice: Equatable {
        let kind: RestartKind
        private let id = UUID()
    }

    var restartedSessionNotices: [TerminalPane.ID: SessionRestartNotice] = [:]

    func clearSessionRestartNotice(for paneID: TerminalPane.ID, afterLayout: Bool = false) {
        guard let noticeID = restartedSessionNotices[paneID] else { return }
        if afterLayout {
            // A delayed cleanup must not erase a newer attach outcome.
            DispatchQueue.main.async { [weak self] in
                guard self?.restartedSessionNotices[paneID] == noticeID else { return }
                self?.clearSessionRestartNotice(for: paneID)
            }
        } else {
            restartedSessionNotices.removeValue(forKey: paneID)
        }
    }

    enum Readiness: String {
        case uninitialized
        case ready
        case failed
    }

    static var didInitializeProcess = false
    static var didLogConfigEnvironment = false

    /// Last collision set the menu-binding-collision warning actually logged.
    /// `makeGhosttyConfig` (and therefore `logMenuBindingCollisionsIfAny`) runs
    /// on every `initialize()`/`reload()`/`applyTerminalAppearance(_:)` call —
    /// including the 75ms-debounced settings-drag path in
    /// `TerminalAppearanceSync.swift` — so a single slider drag can trigger it
    /// dozens of times. A `Set` (not a fire-once `Bool` like
    /// `didLogConfigEnvironment`) so a collision set that clears and later
    /// reappears logs again instead of going silent forever after the first hit.
    static var lastLoggedCollisions: Set<String> = []

    #if DEBUG
        nonisolated static let logger = Logger(
            subsystem: "com.interactivebuffoonery.awesomux",
            category: "GhosttyRuntimeMemory"
        )
    #endif

    nonisolated static let configEnvironmentLogger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "GhosttyConfigEnvironment"
    )

    nonisolated static let terminalDiagnosticsLogger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "TerminalDiagnostics"
    )

    nonisolated static let terminalDiagnosticsEnabled =
        TerminalDiagnosticsConfiguration.isEnabled()

    // `nonisolated(unsafe)` is load-bearing: deinit on a `@MainActor` class is
    // itself nonisolated and can't read MainActor-isolated stored properties.
    // SwiftUI releases `@State` values on the main thread, so in practice both
    // pointers are written and freed from MainActor. If GhosttyRuntime ever
    // gets retained from a non-MainActor context, route the frees through a
    // sync MainActor hop instead of relaxing this invariant.
    @ObservationIgnored
    nonisolated(unsafe) var config: ghostty_config_t?

    @ObservationIgnored
    nonisolated(unsafe) var app: ghostty_app_t?

    @ObservationIgnored
    var eventLoopWatchdog: GhosttyEventLoopWatchdog?

    /// Reused across watchdog replacements so a stuck OSLog XPC query cannot
    /// accumulate one blocked worker and queue per terminal reload.
    @ObservationIgnored
    lazy var eventLoopFaultSource: any GhosttyFaultLogSource =
        OSLogGhosttyFaultSource()

    @ObservationIgnored
    var applicationInputObserverTokens: [NSObjectProtocol] = []

    @ObservationIgnored
    let secureInputCoordinator = SecureInputCoordinator()

    @ObservationIgnored
    nonisolated(unsafe) private(set) var surfaceViews: [TerminalPane.ID: GhosttySurfaceNSView] = [:]
    @ObservationIgnored private var interactiveSplitSources: [TerminalPane.ID: TerminalPane.ID] = [:]

    @ObservationIgnored
    private var commandRetryTasks: [TerminalPane.ID: Task<Void, Never>] = [:]
    @ObservationIgnored
    var commandRetryClock: any Clock<Duration> = ContinuousClock()

    private(set) var surfaceCacheRevision: UInt64 = 0
    /// Bumped when a live pane's surface view reports itself orphaned by
    /// container churn (see `noteOrphanedSurfaceView`). Read into
    /// `GhosttySurfaceRepresentable` so the bump forces an `updateNSView`
    /// pass, whose `mount()` re-adopts the orphan (INT-600).
    private(set) var surfaceRemountNudgeRevision: UInt64 = 0
    private(set) var isScrollbackDumpSheetPresented = false

    @ObservationIgnored
    private var scrollbackDumpSheetPaneIDs: Set<TerminalPane.ID> = []

    @ObservationIgnored
    private(set) var commandBridgeRecoveryRecords: [TerminalSessionID: CommandBridgeRecoveryRecord] = [:]

    /// Live remote bridge generations, sharing the runtime's socket ledger.
    @ObservationIgnored
    var bridgeGenerationRegistry: BridgeGenerationRegistry?

    @ObservationIgnored
    let remoteLivenessPoller = RemoteLivenessPoller()
    /// The single per-runtime remote-socket ledger (INT-698): the sole deletion
    /// authority shared by every attach preflight and the generation registry, so
    /// `previousGeneration`/`commit` and every teardown `rm` route through one
    /// record. Constructed in `init`; the registry above is built from it there.
    @ObservationIgnored
    let bridgeSocketLedger = BridgeSocketLedger()

    /// The session-keyed permission-coordinator lookup: the banner,
    /// the focus-prompt command, and the make-before-break teardown all resolve a
    /// live bridge generation's coordinator through here.
    @ObservationIgnored
    let bridgeCoordinatorStore = BridgeCoordinatorStore()
    let localPermissionCoordinator = LocalPermissionCoordinator()

    struct BridgeAttachPreflightEntry {
        let preflight: BridgeAttachPreflight
        var accessGeneration: UInt64
    }

    /// One long-lived attach preflight per remote bridge session, keyed by the
    /// pane's `TerminalSessionID`. Persisted (not rebuilt per attach) because its
    /// `current` listener is the make-before-break handle a reattach uses to break
    /// the previous generation only after the new one publishes; a fresh preflight
    /// each attach would lose that handle and leak forwards across reattaches.
    /// Genuine close / session re-point retires an entry only after its active
    /// attach drains; a same-session replacement reuses it during that window.
    @ObservationIgnored
    var bridgeAttachPreflights: [TerminalSessionID: BridgeAttachPreflightEntry] = [:]

    @ObservationIgnored
    var bridgeAttachPreflightFactoryOverride: (@MainActor (TerminalSessionID) -> BridgeAttachPreflight)?

    @ObservationIgnored
    weak var remoteBrowserSettingsStore: AppSettingsStore?

    @ObservationIgnored
    var agentIntegrationsProvider: @MainActor () -> AgentIntegrationsConfig = { .defaultValue }

    #if DEBUG
        // Set of in-flight surface pointers, used to assert that we never free
        // the same surface twice. Allocator pointer reuse is not a concern here:
        // `freeSurface` is `@MainActor`-isolated, the insert-then-defer-remove
        // is bracketed in one synchronous scope, and the only writer is the
        // single MainActor. If this assertion fires, it's a genuine double-free.
        @ObservationIgnored
        var surfacesBeingFreed: Set<UInt> = []
    #endif

    @ObservationIgnored
    let wakeupCoalescer = GhosttyWakeupCoalescer()

    @ObservationIgnored
    let performanceSampler = PerformanceSampler()

    @ObservationIgnored
    weak var terminalBrowserSettings: TerminalBrowserSettingsModel?
    @ObservationIgnored
    var terminalBrowserLaunchCommands: [TerminalPane.ID: TerminalBrowserLaunch] = [:]

    private(set) var mountedBrowserPanes: Set<TerminalPane.ID> = []

    func queueTerminalBrowserLaunch(
        paneID: TerminalPane.ID, command: String, deadline: ContinuousClock.Instant,
        completion: CheckedContinuation<Bool, Never>? = nil, shouldLaunch: (() -> Bool)? = nil, rollback: (() -> Void)? = nil
    ) {
        terminalBrowserLaunchCommands[paneID] = .init(
            command: command, deadline: deadline, completion: completion, shouldLaunch: shouldLaunch, rollback: rollback)
        mountedBrowserPanes.insert(paneID)
        // An explicit link can replace an exited surface before SwiftUI sees it stop.
        if shouldLaunch != nil { surfaceRemountNudgeRevision &+= 1 }
        Task { @MainActor [weak self] in
            try? await ContinuousClock().sleep(until: deadline, tolerance: .zero)
            guard self?.terminalBrowserLaunchCommands[paneID]?.deadline == deadline else { return }
            self?.expireTerminalBrowserLaunch(paneID)
        }
    }

    struct TerminalBrowserLaunch {
        let command: String
        let deadline: ContinuousClock.Instant
        let completion: CheckedContinuation<Bool, Never>?
        let shouldLaunch: (() -> Bool)?
        let rollback: (() -> Void)?
        var checkingExecutable = false
    }

    func expireTerminalBrowserLaunch(_ paneID: TerminalPane.ID) {
        guard let launch = terminalBrowserLaunchCommands.removeValue(forKey: paneID) else { return }
        discardSurface(for: paneID)
        launch.rollback?()
        launch.completion?.resume(returning: false)
    }

    @ObservationIgnored
    let agentRuntimeEventBridge: AgentRuntimeEventBridge

    @ObservationIgnored
    let diagnosticEventHandler: (LocalDiagnosticEventInput) -> Void

    @ObservationIgnored
    var hasCompletedInitialization = false

    @ObservationIgnored
    var shellActivityDebounceRefreshTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    // Keyed PER PANE so a submit/finish ladder in one pane can't cancel another
    // pane's in-flight ladder. A single shared slot meant a quick finish in one
    // pane cancelled the late (0.50/0.80s) submit samples another pane relies on
    // to catch silent commands — see INT-333.
    @ObservationIgnored
    var shellActivityLifecycleRefreshTasks: [TerminalPane.ID: Task<Void, Never>] = [:]

    /// One runtime-owned task drives passive shell/agent sampling for every
    /// visible surface. Views register only their pane IDs; resolving through
    /// `surfaceViews` each tick avoids a second ownership edge to AppKit views.
    @ObservationIgnored
    var visibleSurfaceSamplingTask: Task<Void, Never>?
    @ObservationIgnored
    var visibleSurfaceSamplingPaneIDs: Set<TerminalPane.ID> = []
    static let visibleSurfaceSampleInterval: Duration = .milliseconds(250)
    static let remoteLivenessSampleInterval: Duration = .seconds(5)
    @ObservationIgnored
    var lastRemoteLivenessSchedule: [TerminalPane.ID: ContinuousClock.Instant] = [:]
    /// Controlled clock for the sampling cadence (swap in tests to drive
    /// ticks deterministically).
    @ObservationIgnored
    var visibleSurfaceSamplingClock: any Clock<Duration> = ContinuousClock()

    @ObservationIgnored
    let terminalAppearanceProvider: @MainActor () -> TerminalAppearancePreferences

    /// Returns whether output-driven needs-attention signaling should
    /// fire. When `false`, the runtime swallows RING_BELL /
    /// DESKTOP_NOTIFICATION actions and does not mark the session as
    /// needing attention. Defaults to `true` for callers that don't
    /// configure the provider (tests, previews).
    @ObservationIgnored
    var outputMarksAttentionProvider: @MainActor () -> Bool = { true }

    @ObservationIgnored
    var clipboardWritePolicyProvider: @MainActor () -> TerminalConfig.ClipboardWritePolicy = {
        .ask
    }

    @ObservationIgnored
    var confirmClipboardReadProvider: @MainActor () -> Bool = { true }

    @ObservationIgnored
    var copyOnSelectProvider: @MainActor () -> TerminalConfig.CopyOnSelect = {
        .inherit
    }

    @ObservationIgnored
    var commandBridgeEnabledProvider: @MainActor () -> Bool = { false }

    @ObservationIgnored
    var createSurfaceOverride: ((NSView, String?, [String: String], String?) -> ghostty_surface_t?)?

    @ObservationIgnored private(set) var readinessRevision: UInt64 = 0
    private(set) var readiness: Readiness = .uninitialized {
        didSet {
            if readiness != oldValue { readinessRevision &+= 1 }
        }
    }
    private(set) var errorMessage: String?

    /// The resolved terminal background color, read back from the finalized
    /// libghostty config (`background` key) on every config build. This is the
    /// color the surface actually paints — in Ghostty-config mode it comes from
    /// the user's own config, which the app otherwise can't see (INT-285). UI
    /// chrome that sits *over* the terminal (the active-pane focus stripe) keys
    /// its contrast off this rather than the app theme. Defaults to the dark
    /// Mocha base until the first config build populates it.
    private(set) var terminalBackgroundColor: NSColor = NSColor(
        srgbRed: 0x1e / 255, green: 0x1e / 255, blue: 0x2e / 255, alpha: 1
    )

    var version: String {
        GhosttyRuntimeProbe.linkedVersion
    }

    var isReady: Bool {
        readiness == .ready
    }

    private(set) var supportsPromptReadiness = false

    init(
        terminalAppearanceProvider: @escaping @MainActor () -> TerminalAppearancePreferences = {
            .defaultValue
        },
        initialClipboardWritePolicy: TerminalConfig.ClipboardWritePolicy = .ask,
        initialConfirmClipboardRead: Bool = true,
        initialCopyOnSelect: TerminalConfig.CopyOnSelect = .inherit,
        initialCommandBridgeEnabled: Bool = false,
        diagnosticEventHandler: @escaping (LocalDiagnosticEventInput) -> Void = { _ in }
    ) {
        self.terminalAppearanceProvider = terminalAppearanceProvider
        self.diagnosticEventHandler = diagnosticEventHandler
        self.agentRuntimeEventBridge = AgentRuntimeEventBridge(
            diagnosticEventHandler: diagnosticEventHandler
        )
        clipboardWritePolicyProvider = { initialClipboardWritePolicy }
        confirmClipboardReadProvider = { initialConfirmClipboardRead }
        copyOnSelectProvider = { initialCopyOnSelect }
        commandBridgeEnabledProvider = { initialCommandBridgeEnabled }
        // Sharing the runtime ledger keeps discard/quit teardown live from
        // construction; both hooks no-op while no generation is registered.
        bridgeGenerationRegistry = BridgeGenerationRegistry(ledger: bridgeSocketLedger)
        initialize()
    }

    deinit {
        // GhosttyRuntime is owned by AwesoMuxApp's @State and consumed
        // through @Environment, both of which release on the main
        // thread. If a future libghostty callback retains the runtime
        // opaque and releases it off-main, the previous
        // `DispatchQueue.main.sync` hop could deadlock — if the
        // background thread is itself blocking the main queue (mid-
        // async execution, holding a lock the main queue is waiting
        // on) the sync would hang the process.
        //
        // Trap loudly instead: dispatchPrecondition crashes with a
        // clear stack so we get a useful crash report rather than a
        // silent hang. If this ever fires, the fix is to make the
        // off-main retain path use an explicit shutdown() method
        // before releasing the last reference, not to layer more
        // deadlock-prone hops here.
        dispatchPrecondition(condition: .onQueue(.main))
        MainActor.assumeIsolated {
            unregisterApplicationInputObservers()
            eventLoopWatchdog?.stop()
            for task in shellActivityDebounceRefreshTasks.values {
                task.cancel()
            }
            for task in shellActivityLifecycleRefreshTasks.values {
                task.cancel()
            }
            shellActivityLifecycleRefreshTasks.removeAll()
            performanceSampler.stop()
            discardAllSurfaces()
        }

        if let app {
            ghostty_app_free(app)
        }

        if let config {
            ghostty_config_free(config)
        }
    }

    func resetConfigurationState() {
        readiness = .uninitialized
        errorMessage = nil
    }

    func markRuntimeReady() {
        readiness = .ready
    }

    func recordConfiguration(_ config: ghostty_config_t, backgroundColor: NSColor?) {
        supportsPromptReadiness = GhosttyConfigManager.supportsPromptReadiness(from: config)
        if let backgroundColor {
            terminalBackgroundColor = backgroundColor
        }
    }
    func fail(_ message: String) {
        readiness = .failed
        errorMessage = message
        diagnosticEventHandler(.terminalFailed)
    }
}

extension GhosttyRuntime {
    func surfaceView(
        sessionStore: SessionStore,
        session: TerminalSession,
        pane: TerminalPane,
        enabledAgentRuntimeFileDropSources: Set<AgentRuntimeSource>,
        grokIconEnabled: Bool
    ) -> GhosttySurfaceNSView {
        if let surfaceView = surfaceViews[pane.id] {
            surfaceView.update(
                sessionStore: sessionStore,
                session: session,
                pane: pane,
                enabledAgentRuntimeFileDropSources: enabledAgentRuntimeFileDropSources,
                grokIconEnabled: grokIconEnabled
            )
            // Intentionally not logged: this fires on every SwiftUI re-render
            // (resize, focus shift, state churn) and floods the unified-log
            // ring buffer. Cache lifecycle is captured by create/discard.
            return surfaceView
        }

        #if DEBUG
            logSurfaceCacheEvent("create-start", sessionID: session.id, paneID: pane.id)
        #endif
        let surfaceView = GhosttySurfaceNSView(
            runtime: self,
            sessionStore: sessionStore,
            session: session,
            pane: pane,
            enabledAgentRuntimeFileDropSources: enabledAgentRuntimeFileDropSources,
            grokIconEnabled: grokIconEnabled
        )
        surfaceViews[pane.id] = surfaceView
        surfaceCacheRevision &+= 1
        #if DEBUG
            logSurfaceCacheEvent("create-finish", sessionID: session.id, paneID: pane.id)
        #endif
        return surfaceView
    }

    func noteInteractiveSplit(_ paneID: TerminalPane.ID, from sourcePaneID: TerminalPane.ID) {
        // Repeated splits can target a sibling that is still waiting to spawn.
        let liveSourceID = interactiveSplitSources[sourcePaneID] ?? sourcePaneID
        guard let source = surfaceViews[liveSourceID], source.hasNativeSurface, source.windowIsVisible else { return }
        interactiveSplitSources[paneID] = liveSourceID
    }

    func isInteractiveSplit(_ pane: GhosttySurfaceNSView, in window: NSWindow) -> Bool {
        guard let sourceID = interactiveSplitSources[pane.paneID],
            let source = surfaceViews[sourceID]
        else { return false }
        return source.hasNativeSurface && source.window === window && source.sessionID == pane.sessionID
    }

    func clearInteractiveSplit(_ paneID: TerminalPane.ID) {
        interactiveSplitSources.removeValue(forKey: paneID)
    }

    func cachedSurfaceView(for paneID: TerminalPane.ID) -> GhosttySurfaceNSView? {
        surfaceViews[paneID]
    }

    /// A cached surface view for a pane that should be on screen found itself
    /// detached from the window after the render churn settled — a split
    /// collapse let the outgoing split subtree update after the surviving
    /// container and steal the view into a container that was then dismantled
    /// (INT-600). Nothing re-runs the surviving container's `mount()` in an
    /// idle app, so nudge SwiftUI: the revision is a stored property of
    /// `GhosttySurfaceRepresentable`, and bumping it re-runs `updateNSView`,
    /// whose `mount()` self-heal re-adopts the orphan.
    func noteOrphanedSurfaceView(paneID: TerminalPane.ID) {
        guard surfaceViews[paneID] != nil else {
            return
        }
        surfaceRemountNudgeRevision &+= 1
    }

    @discardableResult
    func presentSearch(in paneID: TerminalPane.ID) -> Bool {
        guard !isScrollbackDumpSheetPresented,
            let surfaceView = surfaceViews[paneID]
        else {
            return false
        }
        surfaceView.presentSearch()
        return true
    }

    /// Drive a manual remote reconnect on the pane's surface view (INT-697).
    /// The view survives the error latch (`disposeNativeSurface` doesn't evict
    /// it; only `discardSurface` does), so the lookup succeeds for a latched
    /// pane. Returns false when no surface view is registered.
    @discardableResult
    func reconnectRemotePane(in paneID: TerminalPane.ID) -> Bool {
        guard let surfaceView = surfaceViews[paneID] else {
            return false
        }
        surfaceView.reconnectRemotePane()
        return true
    }

    @discardableResult
    func presentScrollbackDump(in paneID: TerminalPane.ID) -> Bool {
        guard !isScrollbackDumpSheetPresented,
            let surfaceView = surfaceViews[paneID]
        else {
            return false
        }
        surfaceView.presentScrollbackDump()
        return true
    }

    func setScrollbackDumpSheetPresented(_ isPresented: Bool, for paneID: TerminalPane.ID) {
        if isPresented {
            scrollbackDumpSheetPaneIDs.insert(paneID)
        } else {
            scrollbackDumpSheetPaneIDs.remove(paneID)
        }
        isScrollbackDumpSheetPresented = !scrollbackDumpSheetPaneIDs.isEmpty
    }

    var scrollbackDumpSheetPaneIDsSnapshot: [TerminalPane.ID] {
        Array(scrollbackDumpSheetPaneIDs)
    }

    /// Sheet-wedge heal (issue #202): the dump flag is raised at request time,
    /// so a sheet that never mounts leaves it latched — which disables the
    /// find/scrollback command surface app-wide AND blocks `presentSearch`'s
    /// own guard. Per-pane so a heal never touches a sibling pane's live dump;
    /// dismiss through the surface view when one exists so flag and sheet
    /// state stay coherent.
    func healScrollbackDumpSheetFlag(for paneID: TerminalPane.ID) {
        if let surfaceView = surfaceViews[paneID] {
            surfaceView.dismissScrollbackDump()
        } else {
            setScrollbackDumpSheetPresented(false, for: paneID)
        }
    }

    func commandBridgeRecoveryRecord(
        for terminalSessionID: TerminalSessionID
    ) -> CommandBridgeRecoveryRecord {
        if let record = commandBridgeRecoveryRecords[terminalSessionID] {
            return record
        }

        let record = CommandBridgeRecoveryRecord(terminalSessionID: terminalSessionID)
        commandBridgeRecoveryRecords[terminalSessionID] = record
        return record
    }

    func discardCommandBridgeRecoveryRecord(for terminalSessionID: TerminalSessionID) {
        commandBridgeRecoveryRecords.removeValue(forKey: terminalSessionID)
    }

    /// Types chrome-originated text (e.g. the Path Bar's ⌥-checkout or the document
    /// nudge) into a pane's surface as if the user had typed it.
    ///
    /// Returns `true` when the pane has a live surface and the text was staged;
    /// `false` when no surface exists for `paneID` (process exited, pane not yet
    /// spawned). The nudge button uses the return value to disable itself rather than
    /// silently no-op when the target terminal's process has died.
    @discardableResult
    func sendText(
        _ text: String,
        toPane paneID: TerminalPane.ID,
        focusingSurface: Bool = true
    ) -> Bool {
        guard let surface = surfaceViews[paneID], !surface.pane.isBrowser, surface.hasNativeSurface else { return false }
        if focusingSurface {
            return surface.writeFromChrome(text)
        } else {
            return surface.sendText(text)
        }
    }

    @discardableResult
    func scheduleCommandRetry(toPane paneID: TerminalPane.ID, action: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        cancelCommandRetry(toPane: paneID)
        let clock = commandRetryClock
        let task = Task { @MainActor [weak self] in
            do { try await clock.sleep(for: .milliseconds(80)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.commandRetryTasks[paneID] = nil
            action()
        }
        commandRetryTasks[paneID] = task
        return task
    }

    func cancelCommandRetry(toPane paneID: TerminalPane.ID) {
        commandRetryTasks.removeValue(forKey: paneID)?.cancel()
    }

    /// Queued commands submit separately: surface text is a bracketed paste,
    /// so a newline inside it does not press Return at an interactive prompt.
    @discardableResult
    func submitCommand(_ command: String, toPane paneID: TerminalPane.ID) -> Bool {
        guard let surface = surfaceViews[paneID], !surface.pane.isBrowser, surface.hasNativeSurface else { return false }
        let refreshShellActivity = surface.isShellPane
        guard surface.sendText(command) else { return false }
        surface.prepareShellActivityCommandSubmit(shouldRefreshShellActivity: refreshShellActivity)
        let accepted = surface.performBindingAction("text:\\r")
        surface.scheduleShellActivityRefreshIfCommandSubmitted(
            handled: accepted, shouldRefreshShellActivity: refreshShellActivity
        )
        return accepted
    }

    /// Restores first responder to a pane's live surface. Used when a chrome
    /// sheet (the rich-input composer) dismisses, so keyboard/VoiceOver focus
    /// lands on the terminal the composed text targets rather than being
    /// stranded. No-ops when the surface is gone.
    func focusSurface(toPane paneID: TerminalPane.ID) {
        guard let surface = surfaceViews[paneID] else { return }
        if surface.window?.makeFirstResponder(surface) == true {
            surface.setAccessibilityFocused(true)
        }
    }
}

extension GhosttyRuntime {
    func discardSurface(for paneID: TerminalPane.ID, preservingRestartNotice: Bool = false) {
        terminalBrowserLaunchCommands.removeValue(forKey: paneID)?.completion?.resume(returning: false)
        mountedBrowserPanes.remove(paneID)
        clearInteractiveSplit(paneID)
        if !preservingRestartNotice {
            clearSessionRestartNotice(for: paneID, afterLayout: true)
        }
        cancelCommandRetry(toPane: paneID)
        // Stop a closed pane's submit/finish ladder from waking up to re-sample
        // a surface set it no longer belongs to. Done before the surface-view
        // guard so a redundant discard (surface already gone, ladder still
        // in-flight) still cancels the orphaned task.
        shellActivityLifecycleRefreshTasks.removeValue(forKey: paneID)?.cancel()
        lastRemoteLivenessSchedule[paneID] = nil
        if let workspaceID = surfaceViews[paneID]?.sessionID {
            Task {
                await remoteLivenessPoller.cancel(
                    workspaceID: workspaceID,
                    paneID: paneID
                )
            }
        }
        noteSurfaceVisibility(paneID: paneID, isVisible: false)
        secureInputCoordinator.removePane(paneID)
        guard let surfaceView = surfaceViews.removeValue(forKey: paneID) else {
            #if DEBUG
                logSurfaceCacheEvent("discard-miss", paneID: paneID)
            #endif
            return
        }
        RemoteMarkdownFetchProgressCoordinator.shared.unregisterSurface(surfaceView)
        surfaceCacheRevision &+= 1

        // Resolve the recovery-record key from the linked record, the active bridge
        // session, or — when neither is set yet — the pane's own terminalSessionID.
        // That last fallback covers a healed pane re-foregrounded but not yet
        // re-attached: its fresh view's `commandBridgeSessionID` is still nil, so a
        // genuine close in that pre-attach window would otherwise leave the record
        // (preserved by the earlier heal) orphaned. The pane always carries its
        // terminalSessionID, so the key is always recoverable.
        let recoverySessionID =
            surfaceView.commandBridgeRecoveryRecord?.terminalSessionID
            ?? surfaceView.commandBridgeSessionID
            ?? surfaceView.pane.terminalSessionID
        let preservesRecoveryRecord = surfaceView.ignoresProcessExitAfterCommandBridgeHeal

        localPermissionCoordinator.retire(paneID: paneID)
        agentRuntimeEventBridge.stopWatching(paneID: paneID)
        surfaceView.disposeNativeSurface()
        surfaceView.removeFromSuperview()
        // The heal sets `ignoresProcessExitAfterCommandBridgeHeal` to keep the record
        // alive across the view swap; every other discard is a genuine teardown, so
        // free the record (no-op when the pane never had one).
        if BridgeGenerationRegistry.shouldTearDown(preservesRecoveryRecord: preservesRecoveryRecord) {
            discardCommandBridgeRecoveryRecord(for: recoverySessionID)
            // Genuine close also drops the session's long-lived attach preflight —
            // a heal keeps it so the successor's re-mint can break the previous
            // generation through its retained listener handle.
            retireBridgeAttachPreflightAndGeneration(for: recoverySessionID)
            // Genuine close: break this session's live bridge generation now
            // (cancel the reverse forward, rm the remote socket by exact ledger
            // path, shut the listener). The heal branch deliberately does none of
            // this — the generation is transferred, and the attach sequence breaks
            // the old one only after the successor publishes (the recovery-record
            // survival contract). Fire-and-forget: teardown is async best-effort
            // and must not block the discard, which runs during AppKit layout.
        }
        #if DEBUG
            logSurfaceCacheEvent("discard", paneID: paneID)
        #endif
    }

    func discardSurfaces(for session: TerminalSession) {
        #if DEBUG
            logSurfaceCacheEvent(
                "discard-session-start",
                sessionID: session.id,
                paneID: session.activePaneID
            )
        #endif
        // Tear down each pane's surface, then free its command-bridge recovery
        // record. A daemon-death heal that bailed before remount (pane unmounted,
        // no container) preserves the record but evicts the surface, so the
        // per-pane `discardSurface` can't reach it (cache-miss → early return). The
        // session is closing here, so drop every pane's record directly by
        // terminalSessionID — otherwise it leaks for the app's lifetime.
        //
        // Also tear down bridge preflight/registry on cache-miss: without this,
        // a healed-but-unmounted workspace close left reverse-forwards and
        // listeners live until app quit.
        for pane in session.panes {
            discardSurface(for: pane.id)
            discardCommandBridgeRecoveryRecord(for: pane.terminalSessionID)
            retireBridgeAttachPreflightAndGeneration(for: pane.terminalSessionID)
        }
        #if DEBUG
            logSurfaceCacheEvent(
                "discard-session-finish",
                sessionID: session.id,
                paneID: session.activePaneID
            )
        #endif
    }

    func discardAllSurfaces() {
        for paneID in Array(terminalBrowserLaunchCommands.keys) { expireTerminalBrowserLaunch(paneID) }
        mountedBrowserPanes.removeAll()
        interactiveSplitSources.removeAll()
        for task in commandRetryTasks.values { task.cancel() }
        commandRetryTasks.removeAll()
        #if DEBUG
            logSurfaceCacheEvent("discard-all-start")
        #endif
        localPermissionCoordinator.retireAll()
        agentRuntimeEventBridge.stopWatchingAll()
        for task in shellActivityLifecycleRefreshTasks.values {
            task.cancel()
        }
        shellActivityLifecycleRefreshTasks.removeAll()
        visibleSurfaceSamplingPaneIDs.removeAll()
        stopVisibleSurfaceSamplingIfIdle()
        secureInputCoordinator.reset()
        for surfaceView in surfaceViews.values {
            RemoteMarkdownFetchProgressCoordinator.shared.unregisterSurface(surfaceView)
            surfaceView.disposeNativeSurface()
            surfaceView.removeFromSuperview()
        }

        surfaceViews.removeAll()
        if !restartedSessionNotices.isEmpty {
            restartedSessionNotices.removeAll()
        }
        commandBridgeRecoveryRecords.removeAll()
        #if DEBUG
            logSurfaceCacheEvent("discard-all-finish")
        #endif
    }

    /// True while no pane has spawned its native surface yet — the cold-launch
    /// window where the terminal-detail pane is still being laid out from a
    /// placeholder width toward its settled size. Every such pane (a restored
    /// split mounts several at once, before any has a surface) defers spawn until
    /// its width settles. Once any surface exists the layout is settled, so
    /// user-created panes spawn immediately at their real width.
    func isColdStartSurfacePhase() -> Bool {
        !surfaceViews.values.contains(where: \.hasNativeSurface)
    }

    func discardSurfacesNotIn(_ retainedPaneIDs: Set<TerminalPane.ID>) {
        let stalePaneIDs = Set(surfaceViews.keys).union(commandRetryTasks.keys).union(restartedSessionNotices.keys)
            .union(interactiveSplitSources.keys).subtracting(
                retainedPaneIDs)
        guard !stalePaneIDs.isEmpty else {
            return
        }

        #if DEBUG
            logSurfaceCacheEvent("discard-stale-start")
        #endif
        for paneID in stalePaneIDs {
            discardSurface(for: paneID)
        }
        #if DEBUG
            logSurfaceCacheEvent("discard-stale-finish")
        #endif
    }
}

extension GhosttyRuntime {
    enum DesktopNotificationEffect: Equatable {
        case ignore
        case markNeedsAttention
    }

    nonisolated static func secureInputMode(
        _ mode: ghostty_action_secure_input_e
    ) -> SecureInputCoordinator.Mode? {
        switch mode {
        case GHOSTTY_SECURE_INPUT_ON:
            return .on
        case GHOSTTY_SECURE_INPUT_OFF:
            return .off
        case GHOSTTY_SECURE_INPUT_TOGGLE:
            return .toggle
        default:
            return nil
        }
    }

    /// Determines the side effect for a desktop notification.
    ///
    /// The title and body are accepted but intentionally not parsed. Keeping the
    /// payload in this decision point makes callback changes confront the rule:
    /// OSC notifications are output-attention signals, not agent runtime events.
    nonisolated static func desktopNotificationEffect(
        title _: String,
        body _: String,
        outputMarksAttention: Bool
    ) -> DesktopNotificationEffect {
        outputMarksAttention ? .markNeedsAttention : .ignore
    }

}
