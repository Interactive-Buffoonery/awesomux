import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import Observation

@MainActor
@Observable
final class TerminalBrowserSettingsModel {
    enum Status: Equatable {
        case notInstalled, detected, enabled, disabled, unavailable
    }

    struct SetupRequest: Identifiable, Equatable {
        let id = UUID()
        let workspaceID: TerminalSession.ID
        let paneID: TerminalPane.ID
        let selectionRevision: UInt64
        let reopening: Bool

        @MainActor
        func source(in store: SessionStore) -> TerminalPane? {
            guard store.selectedSessionID == workspaceID, store.selectionRevision == selectionRevision,
                let pane = store.session(id: workspaceID)?.layout.pane(id: paneID),
                pane.executionPlan == .local, pane.remoteHost == nil,
                pane.pendingRemoteSSHTarget == nil, pane.isBrowser == reopening
            else { return nil }
            return pane
        }
    }

    var setupRequest: SetupRequest?
    @ObservationIgnored var openSettings: (() -> Void)?

    static var backgroundSessionsExplanation: String {
        String(localized: "Browser splits require Keep sessions running in the background to be off.")
    }

    func requestOpen(in workspaceID: TerminalSession.ID, from paneID: TerminalPane.ID, reopening: Bool = false) {
        guard let store, let workspace = store.session(id: workspaceID), store.selectedSessionID == workspaceID else { return }
        let request = SetupRequest(
            workspaceID: workspaceID, paneID: paneID, selectionRevision: store.selectionRevision, reopening: reopening)
        let source = workspace.layout.pane(id: paneID)
        guard source?.executionPlan == .local, source?.remoteHost == nil, source?.pendingRemoteSSHTarget == nil else {
            AppDialog.notice(
                KeyboardShortcutCatalog.openTerminalBrowser.action,
                String(
                    localized: "Terminal Browser can only open from a local pane.", comment: "Browser action unavailable on a remote pane.")
            )
            return
        }
        if !reopening, let existing = workspace.layout.firstDocumentGroup?.entries.first(where: { $0.terminal?.isBrowser == true }) {
            store.setActivePane(id: existing.id, in: workspaceID)
            PrimaryContentFocusRouter.requestTerminalFocus(sessionID: workspaceID, paneID: existing.id, sessionStore: store)
            return
        }
        guard request.source(in: store) != nil else { return }
        guard !settings.terminal.value.commandBridgeEnabled else {
            AppDialog.notice(KeyboardShortcutCatalog.openTerminalBrowser.action, Self.backgroundSessionsExplanation)
            return
        }
        if let bridge = activeBridge {
            Task {
                let executableIsCurrent = await bridge.validateExecutable()
                guard activeBridge === bridge, request.source(in: store) != nil
                else { return }
                if executableIsCurrent {
                    launch(request, using: bridge)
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
        guard let store, let bridge = activeBridge,
            let request = takeSetupRequest(id: id, store: store)
        else { return }
        launch(request, using: bridge)
    }

    private func launch(_ request: SetupRequest, using bridge: TerminalBrowserBridge) {
        guard let store, let runtime, let source = request.source(in: store),
            !settings.terminal.value.commandBridgeEnabled
        else { return }

        let paneID: TerminalPane.ID
        if request.reopening {
            guard !runtime.mountedBrowserPanes.contains(source.id) else { return }
            paneID = source.id
        } else if let existing = store.session(id: request.workspaceID)?.layout.firstDocumentGroup?.entries
            .first(where: { $0.terminal?.isBrowser == true })
        {
            store.setActivePane(id: existing.id, in: request.workspaceID)
            PrimaryContentFocusRouter.requestTerminalFocus(sessionID: request.workspaceID, paneID: existing.id, sessionStore: store)
            return
        } else {
            guard let opened = store.openTerminalTab(in: request.workspaceID, isBrowser: true, sourcePaneID: source.id) else { return }
            paneID = opened
        }

        store.setActivePane(id: paneID, in: request.workspaceID)
        runtime.queueTerminalBrowserLaunch(
            paneID: paneID, command: bridge.openCommand(origin: source.browserOrigin),
            deadline: .now.advanced(by: .seconds(3)))
        PrimaryContentFocusRouter.requestTerminalFocus(sessionID: request.workspaceID, paneID: paneID, sessionStore: store)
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
