import Foundation
import Testing
@testable import AwesoMuxCore

@Suite struct WorkspaceNavigationOrderTests {
    private struct Fixture {
        let first = TerminalSession(title: "a", workingDirectory: "~")
        let second = TerminalSession(title: "b", workingDirectory: "~")
        let third = TerminalSession(title: "c", workingDirectory: "~")
        let fourth = TerminalSession(title: "d", workingDirectory: "~")

        var groups: [SessionGroup] {
            [
                SessionGroup(name: "One", sessions: [first, second]),
                SessionGroup(name: "Two", sessions: [third, fourth]),
            ]
        }
    }

    @Test func traversalWalksEveryWorkspaceWhenAStickyReleasesMidRun() {
        let fixture = Fixture()
        // b starts lifted (needs input). Walking off it releases the sticky, so
        // the order collapses to plain group order on the very next press.
        let lifted = WorkspaceNavigationOrder.liftedFirstSessionIDs(
            in: fixture.groups,
            liftedSessionIDs: [fixture.second.id],
            pinnedSessionIDs: []
        )
        let afterRelease = WorkspaceNavigationOrder.liftedFirstSessionIDs(
            in: fixture.groups,
            pinnedSessionIDs: []
        )
        #expect(lifted == [fixture.second.id, fixture.first.id, fixture.third.id, fixture.fourth.id])
        #expect(afterRelease == [fixture.first.id, fixture.second.id, fixture.third.id, fixture.fourth.id])

        var selection = fixture.second.id
        var run: WorkspaceNavigationOrder.TraversalRun?
        var visited = [selection]
        // First press sees the lifted order; every later press sees the
        // released one — the reorder the run has to survive.
        for press in 0..<3 {
            guard
                let step = WorkspaceNavigationOrder.step(
                    offset: 1,
                    currentSelection: selection,
                    run: run,
                    freshOrder: press == 0 ? lifted : afterRelease
                )
            else {
                Issue.record("step returned nil mid-traversal")
                return
            }
            selection = step.selection
            run = step.run
            visited.append(selection)
        }
        // Without a pinned run this yields b, a, b, a — c and d never reached.
        #expect(visited == [fixture.second.id, fixture.first.id, fixture.third.id, fixture.fourth.id])
    }

    @Test func closingAnUnselectedWorkspaceMidRunNeverSelectsIt() {
        let fixture = Fixture()
        let order = WorkspaceNavigationOrder.liftedFirstSessionIDs(
            in: fixture.groups,
            pinnedSessionIDs: []
        )
        let first = WorkspaceNavigationOrder.step(
            offset: 1,
            currentSelection: fixture.first.id,
            run: nil,
            freshOrder: order
        )
        #expect(first?.selection == fixture.second.id)

        // c closes while b stays selected, so the run survives — but its
        // captured order still lists c.
        let afterClose = WorkspaceNavigationOrder.liftedFirstSessionIDs(
            in: [
                SessionGroup(name: "One", sessions: [fixture.first, fixture.second]),
                SessionGroup(name: "Two", sessions: [fixture.fourth]),
            ],
            pinnedSessionIDs: []
        )
        let next = WorkspaceNavigationOrder.step(
            offset: 1,
            currentSelection: fixture.second.id,
            run: first?.run,
            freshOrder: afterClose
        )
        #expect(next?.selection == fixture.fourth.id)
        #expect(next?.run?.order.contains(fixture.third.id) == false)
    }
}
