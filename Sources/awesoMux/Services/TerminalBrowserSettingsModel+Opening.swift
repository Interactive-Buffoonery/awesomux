import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import GhosttyKit
import Observation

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
            guard await needsLaunch(request, in: existing, using: bridge, store: store, runtime: runtime) else { return }
            paneID = existing.id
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
        finishLaunch(opened, request: request, url: url, paneID: paneID, store: store)
    }

    private func finishLaunch(_ opened: Bool, request: SetupRequest, url: URL, paneID: UUID, store: SessionStore) {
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

    private func needsLaunch(
        _ request: SetupRequest, in existing: TerminalPane, using bridge: TerminalBrowserBridge,
        store: SessionStore, runtime: GhosttyRuntime
    ) async -> Bool {
        let paneID = existing.id
        guard existing.isLocalBrowserSource else {
            showLinkFailure(request)
            return false
        }
        if request.url == nil || runtime.mountedBrowserPanes.contains(paneID) {
            store.setActivePane(id: paneID, in: request.workspaceID)
            PrimaryContentFocusRouter.requestTerminalFocus(sessionID: request.workspaceID, paneID: paneID, sessionStore: store)
            guard request.url != nil else { return false }
            if let surface = runtime.cachedSurfaceView(for: paneID)?.surface, ghostty_surface_process_exited(surface) {
                runtime.discardSurface(for: paneID)
            } else {
                await openPage(request, in: paneID, using: bridge, store: store, runtime: runtime)
                return false
            }
        }
        return true
    }

    private func browserDeviceReader(_ request: SetupRequest, paneID: UUID, store: SessionStore, runtime: GhosttyRuntime)
        -> (@MainActor @Sendable () -> UInt32?)?
    {
        guard let browserView = runtime.cachedSurfaceView(for: paneID) else { return nil }
        return {
            guard let browser = store.session(id: request.workspaceID)?.layout.pane(id: paneID),
                browser.isBrowser, browser.isLocalBrowserSource, runtime.cachedSurfaceView(for: paneID) === browserView,
                let surface = browserView.surface, !ghostty_surface_process_exited(surface)
            else { return nil }
            // The foreground process can be root's login wrapper, whose terminal we can't read by pid.
            let tty = ghostty_surface_tty_name(surface)
            defer { ghostty_string_free(tty) }
            return TerminalBrowserBridge.terminalDevice(tty.ptr.map { String(cString: $0) })
        }
    }

    private func openPage(
        _ request: SetupRequest, in paneID: UUID, using bridge: TerminalBrowserBridge,
        store: SessionStore, runtime: GhosttyRuntime
    ) async {
        guard let url = request.url, let browserDevice = browserDeviceReader(request, paneID: paneID, store: store, runtime: runtime) else {
            showLinkFailure(request)
            return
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
        handlePageResult(result, for: request)
    }

    private func handlePageResult(_ result: BoundedCommandResult, for request: SetupRequest) {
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
