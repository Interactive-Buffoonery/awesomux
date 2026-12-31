import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import GhosttyKit
import Observation

@MainActor
@Observable
final class TerminalBrowserSettingsModel {
    enum Status: Equatable {
        case notInstalled, detected, enabled, disabled, unavailable
    }

    struct SetupRequest: Identifiable, Equatable, Sendable {
        let id = UUID()
        let workspaceID: TerminalSession.ID
        let paneID: TerminalPane.ID
        let selectionRevision: UInt64
        let reopening: Bool
        let url: URL?
        let terminalSessionID: TerminalSessionID?
        var remember = false

        init(
            workspaceID: UUID, paneID: UUID, selectionRevision: UInt64, reopening: Bool,
            url: URL? = nil, terminalSessionID: TerminalSessionID? = nil
        ) {
            self.workspaceID = workspaceID
            self.paneID = paneID
            self.selectionRevision = selectionRevision
            self.reopening = reopening
            self.url = url
            self.terminalSessionID = terminalSessionID
        }

        @MainActor
        func source(in store: SessionStore) -> TerminalPane? {
            guard store.selectedSessionID == workspaceID, store.selectionRevision == selectionRevision,
                let pane = store.session(id: workspaceID)?.layout.pane(id: paneID),
                pane.isLocalBrowserSource, url != nil || pane.isBrowser == reopening,
                terminalSessionID == nil || pane.terminalSessionID == terminalSessionID
            else { return nil }
            return pane
        }
    }

    var setupRequest: SetupRequest?
    @ObservationIgnored var openSettings: (() -> Void)?

    static var backgroundSessionsExplanation: String {
        String(
            localized: "Opening a split from Terminal Browser requires Keep sessions running in the background to be off.",
            comment: "Browser settings explanation for the command-line split integration."
        )
    }

    private struct Executable: Sendable, Equatable {
        let path: String
        let target: String

        nonisolated init?(path: String) {
            guard let target = TerminalBrowserBridge.executablePath(path) else { return nil }
            self.path = path
            self.target = target
        }
    }

    private nonisolated static let homebrewPaths = [
        "/opt/homebrew/bin/terminal-browser",
        "/usr/local/bin/terminal-browser",
    ]
    nonisolated static let defaultDiscoveryPaths =
        ["~/.local/share/terminal-browser/app/bin/terminal-browser"] + homebrewPaths

    private(set) var status: Status = .notInstalled
    private(set) var issue: String?
    private(set) var isApplying = false
    private var bridge: TerminalBrowserBridge?
    private var choice: Executable?
    private var detected: Executable?
    private var saved: Executable?
    @ObservationIgnored private var approved: Executable?
    @ObservationIgnored private var refreshID = UUID()
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    @ObservationIgnored private weak var runtime: GhosttyRuntime?
    @ObservationIgnored private weak var store: SessionStore?
    private let settings: AppSettingsStore
    private let discoveryPaths: [String]

    init(settings: AppSettingsStore, discoveryPaths: [String] = defaultDiscoveryPaths) {
        self.settings = settings
        self.discoveryPaths = discoveryPaths
        observeSettings()
    }
}

extension TerminalBrowserSettingsModel {
    func requestOpen(in workspaceID: TerminalSession.ID, from paneID: TerminalPane.ID, reopening: Bool = false) {
        guard let store, let workspace = store.session(id: workspaceID), store.selectedSessionID == workspaceID else { return }
        let request = SetupRequest(
            workspaceID: workspaceID, paneID: paneID, selectionRevision: store.selectionRevision, reopening: reopening)
        guard let source = workspace.layout.pane(id: paneID) else { return }
        guard source.isLocalBrowserSource else {
            AppDialog.notice(
                KeyboardShortcutCatalog.openTerminalBrowser.action,
                String(
                    localized: "Terminal Browser can only open from a local pane.", comment: "Browser action unavailable on a remote pane.")
            )
            return
        }
        if !reopening,
            let existing = workspace.layout.firstDocumentGroup?.entries.first(where: { $0.terminal?.isBrowser == true })?.terminal
                ?? (source.isBrowser ? source : nil)
        {
            store.setActivePane(id: existing.id, in: workspaceID)
            PrimaryContentFocusRouter.requestTerminalFocus(sessionID: workspaceID, paneID: existing.id, sessionStore: store)
            return
        }
        requestOpen(request)
    }

    var localLinkDestination: TerminalConfig.LocalLinkDestination {
        settings.terminal.value.localLinkDestination
    }

    func rememberLocalLinkDestination(_ destination: TerminalConfig.LocalLinkDestination) {
        settings.updateLocalLinkDestination(destination)
    }

    /// The sheet only appears for Ask Each Time, so any other value is a newer choice made while the link was opening.
    func rememberAfterOpening(_ destination: TerminalConfig.LocalLinkDestination) {
        guard localLinkDestination == .ask else { return }
        rememberLocalLinkDestination(destination)
    }

    /// Floating panels keep their own store and have no place for a browser tab.
    func canOpen(from source: SessionStore) -> Bool {
        store === source
    }

    func requestOpen(_ request: SetupRequest) {
        guard let store, request.source(in: store) != nil else { return }
        if let bridge = activeBridge {
            Task {
                let executableIsCurrent = await bridge.validateExecutable()
                guard activeBridge === bridge, request.source(in: store) != nil
                else { return }
                if executableIsCurrent {
                    await launch(request, using: bridge)
                } else {
                    await refresh()
                    if setupRequest == nil, request.source(in: store) != nil {
                        setupRequest = request
                    }
                }
            }
        } else if setupRequest == nil {
            setupRequest = request
        }
    }

    func takeSetupRequest(id: UUID, store: SessionStore) -> SetupRequest? {
        guard let request = setupRequest, request.id == id else { return nil }
        setupRequest = nil
        guard request.source(in: store) != nil else { return nil }
        return request
    }

    func completeSetup(id: UUID) {
        let owner = AppDialog.sheetOwner
        guard let store, let bridge = activeBridge,
            let request = takeSetupRequest(id: id, store: store)
        else { return }
        Task {
            guard await AppDialog.waitForSheetSlot(on: owner),
                setupRequest == nil, activeBridge === bridge, request.source(in: store) != nil
            else { return }
            await launch(request, using: bridge)
        }
    }

    private func launch(_ request: SetupRequest, using bridge: TerminalBrowserBridge) async {
        guard let store, let runtime, activeBridge === bridge, let source = request.source(in: store) else { return }

        let paneID: TerminalPane.ID
        let existing =
            store.session(id: request.workspaceID)?.layout.firstDocumentGroup?.entries
            .compactMap(\.terminal).first(where: \.isBrowser) ?? (source.isBrowser ? source : nil)
        if request.reopening {
            guard !runtime.mountedBrowserPanes.contains(source.id) else { return }
            paneID = source.id
        } else if let existing {
            paneID = existing.id
            guard existing.isLocalBrowserSource else {
                showLinkFailure(request)
                return
            }
            if request.url == nil || runtime.mountedBrowserPanes.contains(paneID) {
                store.setActivePane(id: paneID, in: request.workspaceID)
                PrimaryContentFocusRouter.requestTerminalFocus(sessionID: request.workspaceID, paneID: paneID, sessionStore: store)
                guard request.url != nil else { return }
                if let surface = runtime.cachedSurfaceView(for: paneID)?.surface, ghostty_surface_process_exited(surface) {
                    runtime.discardSurface(for: paneID)
                } else {
                    await openPage(request, in: paneID, using: bridge, store: store, runtime: runtime)
                    return
                }
            }
        } else {
            guard let opened = store.openTerminalTab(in: request.workspaceID, isBrowser: true, sourcePaneID: source.id) else {
                showLinkFailure(request)
                return
            }
            paneID = opened
        }

        store.setActivePane(id: paneID, in: request.workspaceID)
        let command = bridge.openCommand(target: request.url?.absoluteString ?? source.browserOrigin)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        guard let url = request.url else {
            runtime.queueTerminalBrowserLaunch(paneID: paneID, command: command, deadline: deadline)
            PrimaryContentFocusRouter.requestTerminalFocus(sessionID: request.workspaceID, paneID: paneID, sessionStore: store)
            return
        }
        let opened = await withCheckedContinuation { continuation in
            runtime.queueTerminalBrowserLaunch(
                paneID: paneID, command: command, deadline: deadline, completion: continuation,
                shouldLaunch: {
                    guard request.source(in: store) != nil,
                        let browser = store.session(id: request.workspaceID)?.layout.pane(id: paneID)
                    else { return false }
                    return browser.isBrowser && browser.isLocalBrowserSource
                })
            PrimaryContentFocusRouter.requestTerminalFocus(sessionID: request.workspaceID, paneID: paneID, sessionStore: store)
        }
        let liveSource = request.source(in: store)
        if opened {
            store.recordBrowserLaunchOrigin(url, sessionID: request.workspaceID, paneID: paneID)
        }
        guard liveSource != nil else { return }
        if opened {
            if request.remember { rememberAfterOpening(.terminalBrowser) }
        } else {
            showLinkFailure(request)
        }
    }

    private func openPage(
        _ request: SetupRequest, in paneID: UUID, using bridge: TerminalBrowserBridge,
        store: SessionStore, runtime: GhosttyRuntime
    ) async {
        guard let url = request.url, let browserView = runtime.cachedSurfaceView(for: paneID) else {
            showLinkFailure(request)
            return
        }
        let browserDevice: @MainActor @Sendable () -> UInt32? = {
            guard let browser = store.session(id: request.workspaceID)?.layout.pane(id: paneID),
                browser.isBrowser, browser.isLocalBrowserSource, runtime.cachedSurfaceView(for: paneID) === browserView,
                let surface = browserView.surface, !ghostty_surface_process_exited(surface)
            else { return nil }
            // The foreground process can be root's login wrapper, whose terminal we can't read by pid.
            let tty = ghostty_surface_tty_name(surface)
            defer { ghostty_string_free(tty) }
            return TerminalBrowserBridge.terminalDevice(tty.ptr.map { String(cString: $0) })
        }

        guard let device = browserDevice() else {
            showLinkFailure(request)
            return
        }
        let isCurrent: @MainActor @Sendable () -> Bool = {
            self.activeBridge === bridge && request.source(in: store) != nil && browserDevice() == device
        }
        let listing = await bridge.runCLI(["ls", "--all", "--json"], while: isCurrent)
        guard request.source(in: store) != nil else { return }
        guard isCurrent(), let data = listing.completeData else {
            showLinkFailure(request)
            return
        }
        let key = await Task.detached(priority: .utility) {
            TerminalBrowserBridge.browserKey(in: data, on: device)
        }.value
        guard request.source(in: store) != nil else { return }
        guard isCurrent(), let key else {
            showLinkFailure(request)
            return
        }
        let result = await bridge.runCLI(["new-tab", "--browser", key, url.absoluteString], while: isCurrent)
        guard request.source(in: store) != nil else { return }
        switch result {
        case .success, .outputTruncated:
            if request.remember { rememberAfterOpening(.terminalBrowser) }
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Link opened in Terminal Browser.", comment: "VoiceOver announcement for a new page in a running browser."))
        case .timedOut, .outputNotDrained:
            showLinkFailure(request, outcomeUnknown: true)
        default:
            showLinkFailure(request)
        }
    }

    private func showLinkFailure(_ request: SetupRequest, outcomeUnknown: Bool = false) {
        guard let url = request.url else { return }
        AppDialog.notice(
            String(localized: "Couldn’t open the link in Terminal Browser.", comment: "Terminal Browser link delivery failed."),
            outcomeUnknown
                ? String(localized: "The link may already be open.", comment: "Terminal Browser did not confirm the new page in time.")
                : "",
            actionTitle: String(localized: "Open in Default Browser", comment: "Open a local link in the Mac’s default browser.")
        ) {
            GhosttyRuntime.openURL(url)
        }
    }
}

extension TerminalBrowserSettingsModel {
    func attach(runtime: GhosttyRuntime, store: SessionStore) {
        self.runtime = runtime
        self.store = store
        runtime.terminalBrowserSettings = self
        let processID = ProcessInfo.processInfo.processIdentifier
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                app.processIdentifier == processID
            else { return }
            Task { @MainActor in await self?.refresh() }
        }
        // Restored shells read the socket path once at launch, so an enabled bridge must exist before any of them start.
        let terminal = settings.terminal.value
        if canEdit, let enabledPath = terminal.terminalBrowserExecutable {
            apply(
                Executable(path: enabledPath), enabledPath: enabledPath,
                savedPath: terminal.terminalBrowserSavedExecutable)
        }
    }

    var isPreviewingChoice: Bool { choice != nil }

    var path: String? {
        let terminal = settings.terminal.value
        return choice?.path ?? terminal.terminalBrowserExecutable ?? terminal.terminalBrowserSavedExecutable ?? detected?.path
    }

    var canEdit: Bool {
        !settings.isDiskConfigInvalid && settings.loadSource != .unreadableExistingFile
    }

    var canEnable: Bool { choice != nil || (status != .enabled && (saved != nil || detected != nil)) }
    var canDisable: Bool { settings.terminal.value.terminalBrowserExecutable != nil }

    func chooseExecutable(_ path: String?) async {
        guard let path, canEdit, !isApplying else { return }
        isApplying = true
        defer { isApplying = false }
        let executable = await Task.detached(priority: .utility) { Executable(path: path) }.value
        guard canEdit, !stopped else {
            await refresh()
            return
        }
        guard let executable else {
            issue = Self.invalidExecutable
            return
        }
        choice = executable
        issue = nil
        await refresh()
    }

    func enable() async {
        guard canEdit, !isApplying, let candidate = choice ?? saved ?? detected else { return }
        isApplying = true
        defer { isApplying = false }
        let previous = settings.terminal.value
        let current = await Task.detached(priority: .utility) { Executable(path: candidate.path) }.value
        guard canEdit, !stopped else {
            await refresh()
            return
        }
        guard let current, current == candidate || Self.isHomebrewPath(candidate.path) else {
            issue = Self.invalidExecutable
            await refresh()
            return
        }
        let path = Self.isHomebrewPath(candidate.path) ? candidate.path : current.target
        settings.updateTerminalBrowser(from: previous, executable: path, savedExecutable: nil)
        if settings.terminal.value.terminalBrowserExecutable == path {
            choice = nil
            issue = nil
        } else if settings.latestError == nil {
            issue = Self.changedOnDisk
        }
        await refresh()
    }

    func disable() async {
        setupRequest = nil
        guard canEdit, !isApplying, let path = settings.terminal.value.terminalBrowserExecutable else { return }
        isApplying = true
        defer { isApplying = false }
        settings.updateTerminalBrowser(from: settings.terminal.value, executable: nil, savedExecutable: path)
        if settings.terminal.value.terminalBrowserExecutable == nil {
            choice = nil
            issue = nil
        } else if settings.latestError == nil {
            issue = Self.changedOnDisk
        }
        await refresh()
    }

    func refresh() async {
        guard !stopped else { return }
        let id = UUID()
        refreshID = id
        let enabledPath = settings.terminal.value.terminalBrowserExecutable
        let savedPath = settings.terminal.value.terminalBrowserSavedExecutable
        if approved?.path != enabledPath {
            approved = nil
            stopBridge()
        }
        guard canEdit else {
            stopBridge()
            status = .unavailable
            return
        }

        let paths = discoveryPaths
        let configuredPath = enabledPath ?? savedPath
        let checked = await Task.detached(priority: .utility) {
            if let configuredPath { return Executable(path: configuredPath) }
            return paths.lazy.compactMap { Executable(path: $0) }.first
        }.value
        guard !stopped, refreshID == id, canEdit,
            settings.terminal.value.terminalBrowserExecutable == enabledPath,
            settings.terminal.value.terminalBrowserSavedExecutable == savedPath
        else { return }
        apply(checked, enabledPath: enabledPath, savedPath: savedPath)
    }

    private func apply(_ checked: Executable?, enabledPath: String?, savedPath: String?) {
        let configuredPath = enabledPath ?? savedPath
        saved = enabledPath == nil && savedPath != nil ? checked : nil
        detected = configuredPath == nil ? checked : nil
        guard let enabledPath else {
            status =
                savedPath != nil ? (saved == nil ? .unavailable : .disabled) : ((choice ?? detected) == nil ? .notInstalled : .detected)
            return
        }
        guard let checked, approved == nil || approved == checked || Self.isHomebrewPath(enabledPath) else {
            stopBridge()
            status = .unavailable
            return
        }
        if bridge != nil, approved == checked { return }
        stopBridge()
        approved = checked
        do {
            bridge = try TerminalBrowserBridge(approvedExecutable: checked.target, configuredExecutable: checked.path) {
                [weak self] request, preparation, deadline in
                guard let self, let activeBridge = self.activeBridge else { return TerminalBrowserBridge.disabledResponse }
                if case .executableChanged = preparation {
                    await self.refresh()
                    return ["error": ["message": Self.invalidExecutable]]
                }
                guard let store = self.store, let runtime = self.runtime else { return TerminalBrowserBridge.disabledResponse }
                let response = await TerminalBrowserBridge.response(
                    to: request, preparation: preparation, deadline: deadline, store: store, runtime: runtime
                )
                guard self.activeBridge === activeBridge else { return TerminalBrowserBridge.disabledResponse }
                if request.method == "split", response["result"] != nil { AwesoMuxApp.announceSplit(on: .right) }
                return response
            }
            if choice == nil { issue = nil }
            status = .enabled
        } catch {
            issue = String(localized: "Couldn’t start the Terminal Browser connection. Disable it and try enabling it again.")
            status = .unavailable
        }
    }

    var activeBridge: TerminalBrowserBridge? {
        guard !stopped, canEdit, let approved,
            settings.terminal.value.terminalBrowserExecutable == approved.path
        else { return nil }
        return bridge
    }

    func stop() {
        stopped = true
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        stopBridge()
    }

    private func stopBridge() {
        guard let bridge else { return }
        self.bridge = nil
        bridge.stop()
        if let runtime {
            for paneID in Array(runtime.terminalBrowserLaunchCommands.keys) {
                runtime.expireTerminalBrowserLaunch(paneID)
            }
        }
    }

    private func observeSettings() {
        withObservationTracking {
            _ = settings.terminal.value.terminalBrowserExecutable
            _ = settings.terminal.value.terminalBrowserSavedExecutable
            _ = canEdit
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                self.observeSettings()
                if !self.isApplying { await self.refresh() }
            }
        }
    }

    private nonisolated static func isHomebrewPath(_ path: String) -> Bool {
        homebrewPaths.contains((path as NSString).expandingTildeInPath)
    }

    private static var changedOnDisk: String {
        String(localized: "Browser settings changed on disk. Review the executable and try again.")
    }

    private static var invalidExecutable: String {
        String(localized: "Terminal Browser’s executable is missing or can’t run. Choose an executable file and try again.")
    }
}
