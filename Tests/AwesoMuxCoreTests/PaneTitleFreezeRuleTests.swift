import Foundation
import Testing
@testable import AwesoMuxCore

@Suite
struct PaneTitleFreezeRuleTests {
    private func session(title: String = "shell") -> TerminalSession {
        TerminalSession(title: title, workingDirectory: "~")
    }

    @Test
    func resetClearsFlagAndReadoptsLiveTitle() throws {
        var workspace = session()
        let paneID = workspace.activePaneID
        workspace = try #require(
            PaneLayoutReducer.updatePane(
                in: workspace, paneID: paneID, title: "claude", workingDirectory: nil, localHostnames: []
            ))
        workspace = try #require(PaneLayoutReducer.renamePane(in: workspace, paneID: paneID, title: "My Backend"))
        // While frozen the live title keeps being cached.
        workspace = try #require(
            PaneLayoutReducer.updatePane(
                in: workspace, paneID: paneID, title: "zsh", workingDirectory: nil, localHostnames: []
            ))
        workspace = try #require(PaneLayoutReducer.resetPaneTitle(in: workspace, paneID: paneID))
        #expect(workspace.layout.pane(id: paneID)?.isTitleUserEdited == false)
        #expect(workspace.layout.pane(id: paneID)?.title == "zsh")
    }

    @Test
    func renameRejectsBlankTitle() {
        let workspace = session()
        #expect(PaneLayoutReducer.renamePane(in: workspace, paneID: workspace.activePaneID, title: "   ") == nil)
    }

    // MARK: - Lone-pane carve-out (agent renames must be visible)

    @Test
    func lonePinnedPaneWorkspaceTitleIgnoresLaterLiveTitle() throws {
        var workspace = session(title: "claude")
        let paneID = workspace.activePaneID
        workspace = try #require(PaneLayoutReducer.renamePane(in: workspace, paneID: paneID, title: "My Backend"))
        // A later OSC title keeps being cached for reset, but must not clobber
        // the pinned workspace title while the pane stays lone + pinned.
        workspace = try #require(
            PaneLayoutReducer.updatePane(
                in: workspace, paneID: paneID, title: "zsh", workingDirectory: nil, localHostnames: []
            ))
        #expect(workspace.title == "My Backend")
        #expect(workspace.layout.pane(id: paneID)?.title == "My Backend")
        #expect(workspace.layout.pane(id: paneID)?.isTitleUserEdited == true)
        #expect(workspace.layout.pane(id: paneID)?.liveTerminalTitle == "zsh")
    }

    @Test
    func userRenamedWorkspaceStillWinsOverLonePaneRename() throws {
        var workspace = session(title: "My Workspace")
        workspace.isTitleUserEdited = true
        let paneID = workspace.activePaneID
        workspace = try #require(PaneLayoutReducer.renamePane(in: workspace, paneID: paneID, title: "My Backend"))
        // The pane pin lands, but the user's explicit workspace name wins.
        #expect(workspace.layout.pane(id: paneID)?.title == "My Backend")
        #expect(workspace.title == "My Workspace")
    }

    @Test(
        "split and recycle never leak a custom name",
        arguments: [
            (false, false), (false, true), (true, false), (true, true),
        ])
    func newPaneTitle(restored: Bool, recycle: Bool) throws {
        var source: TerminalSession
        if restored {
            var pane = TerminalPane(title: "My Backend", workingDirectory: "~/Development/awesomux", executionPlan: .local)
            pane.isTitleUserEdited = true
            source = TerminalSession(title: "ws", workingDirectory: "~", layout: .pane(pane))
        } else {
            source = session(title: "claude")
            let id = source.activePaneID
            source = try #require(
                PaneLayoutReducer.updatePane(in: source, paneID: id, title: "zsh", workingDirectory: nil, localHostnames: []))
            source = try #require(PaneLayoutReducer.renamePane(in: source, paneID: id, title: "My Backend"))
        }
        let result: TerminalSession
        if recycle {
            result = try #require(PaneLayoutReducer.recycleActivePane(in: source, now: Date())).session
        } else {
            result = try #require(PaneLayoutReducer.splitActivePane(in: source, orientation: .vertical, now: Date())).session
        }
        let pane = try #require(result.activePane)
        #expect(pane.title == (restored ? "awesomux" : "zsh"))
        #expect(!pane.isTitleUserEdited)
        #expect(result.title != "My Backend")
    }
}
