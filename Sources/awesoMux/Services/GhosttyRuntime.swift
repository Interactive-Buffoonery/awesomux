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

    var restartedSessionNotices: [TerminalPane.ID: SessionRestartNotice] = [:]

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
    @ObservationIgnored var interactiveSplitSources: [TerminalPane.ID: TerminalPane.ID] = [:]

    @ObservationIgnored
    var commandRetryTasks: [TerminalPane.ID: Task<Void, Never>] = [:]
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

}

extension GhosttyRuntime {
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

    func cacheSurface(_ view: GhosttySurfaceNSView, for paneID: TerminalPane.ID) {
        surfaceViews[paneID] = view
        surfaceCacheRevision &+= 1
    }

    func removeCachedSurface(for paneID: TerminalPane.ID) -> GhosttySurfaceNSView? {
        guard let view = surfaceViews.removeValue(forKey: paneID) else { return nil }
        RemoteMarkdownFetchProgressCoordinator.shared.unregisterSurface(view)
        surfaceCacheRevision &+= 1
        return view
    }

    func clearSurfaceCache() {
        surfaceViews.removeAll()
        if !restartedSessionNotices.isEmpty {
            restartedSessionNotices.removeAll()
        }
        commandBridgeRecoveryRecords.removeAll()
    }

    func markBrowserPaneMounted(_ paneID: TerminalPane.ID, needsRemount: Bool) {
        mountedBrowserPanes.insert(paneID)
        if needsRemount { surfaceRemountNudgeRevision &+= 1 }
    }

    func cancelBrowserLaunch(for paneID: TerminalPane.ID) {
        terminalBrowserLaunchCommands.removeValue(forKey: paneID)?.completion?.resume(returning: false)
        mountedBrowserPanes.remove(paneID)
    }

    func cancelAllBrowserLaunches() {
        for paneID in Array(terminalBrowserLaunchCommands.keys) { expireTerminalBrowserLaunch(paneID) }
        mountedBrowserPanes.removeAll()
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
}
