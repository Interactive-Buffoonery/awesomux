import AwesoMuxCore
import AwesoMuxLocalAPI
import Darwin
import Foundation
import Synchronization

extension TerminalBrowserBridge {
    private static func error(_ message: String) -> [String: Any] { ["error": ["message": message]] }

    static func response(
        to request: Request, preparation: SplitPreparation?, deadline: ContinuousClock.Instant, store: SessionStore, runtime: GhosttyRuntime
    ) async -> [String: Any] {
        if request.method == "hello" {
            guard request.params.protocolVersion == 1 else {
                return error(
                    String(
                        localized: "Unsupported protocol",
                        comment: "Terminal Browser error when the client protocol version is not supported."))
            }
            return ["result": ["name": "awesoMux", "methods": ["getCurrentPane", "split"]]]
        }

        guard request.method == "getCurrentPane" || request.method == "split" else {
            return error(
                String(
                    localized: "Unsupported request",
                    comment: "Terminal Browser error when the client requests an unknown method."))
        }

        guard let tty = request.params.tty,
            let device = terminalDevice(tty),
            let caller = request.caller,
            terminalDevice(pid: caller.pid) == device,
            let match = runtime.localAPIProcessSources().first(where: { _, source in
                guard case .foreground(let pid) = source else { return false }
                return terminalDevice(pid: pid) == device
            }),
            let workspaceID = store.localAPIWorkspaceIDs()[match.key],
            let workspace = store.session(id: workspaceID),
            let source = workspace.layout.pane(id: match.key),
            case .local = source.executionPlan, !source.isBrowser, source.remoteHost == nil, source.pendingRemoteSSHTarget == nil,
            !runtime.isCommandBridgeEnabled
        else {
            if request.method == "getCurrentPane" { return ["result": ["pane": NSNull()]] }
            return error(
                String(
                    localized: "The caller must be in a local shell pane with the command bridge disabled",
                    comment: "Terminal Browser error when the caller is not in an eligible local pane."))
        }

        let pane = Pane(id: source.id, tab: workspace.id)
        if request.method == "getCurrentPane" {
            return ["result": ["pane": ["id": pane.id.uuidString, "tab": pane.tab.uuidString]]]
        }

        guard request.params.from == pane,
            store.selectedSessionID == workspace.id, workspace.activePaneID == source.id,
            let preparation
        else {
            return error(
                String(
                    localized: "Only the active local pane can open a Terminal Browser split",
                    comment: "Terminal Browser error when the caller tries to split a pane that is not active."))
        }

        return await split(from: pane, preparation: preparation, deadline: deadline, store: store, runtime: runtime)
    }

    private static func split(
        from pane: Pane, preparation: SplitPreparation, deadline: ContinuousClock.Instant,
        store: SessionStore, runtime: GhosttyRuntime
    ) async -> [String: Any] {
        let workspaceID = pane.tab
        if case .rejected(let message) = preparation { return error(message) }
        guard case .launch(let command, let directory, let target) = preparation,
            .now < deadline,
            let newPane = store.splitPane(on: .right, in: workspaceID, workingDirectory: directory, browserTarget: target)
        else {
            return error(
                String(
                    localized: "Could not create the terminal split",
                    comment: "Terminal Browser error when awesoMux cannot add a pane for the browser."))
        }
        runtime.noteInteractiveSplit(newPane, from: pane.id)
        let created = await withCheckedContinuation { completion in
            runtime.queueTerminalBrowserLaunch(
                paneID: newPane, command: command, deadline: deadline, completion: completion,
                rollback: { [weak store] in
                    guard let store, store.sessionIDContainingPane(newPane) == workspaceID,
                        let layout = store.session(id: workspaceID)?.layout, layout.paneCount > 1
                    else { return }
                    _ = store.closePane(id: newPane, in: workspaceID, origin: .processExit)
                })
        }
        if created { return ["result": [String: String]()] }
        return error(
            String(
                localized: "Could not start Terminal Browser in the new pane",
                comment: "Terminal Browser error when the new pane did not start the browser."))
    }
}
