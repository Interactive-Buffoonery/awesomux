import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

extension BridgePermissionCoordinatorTests {
    // MARK: - Session grants

    @Test("a session grant answers an exact {tool,target} match immediately; near-misses do not")
    func sessionGrantExactMatchOnlyAnswersWithoutUI() async {
        let harness = makeHarness()
        let generation = gen(1)
        // Establish a session grant via a user allow(session).
        await deliver(request(id: "r1", tool: "Bash", target: "rm -rf ./build", expiresAtOffset: 1000), generation: generation, to: harness)
        harness.coordinator.allowActive(scope: .session)
        #expect(harness.coordinator.activePrompt == nil)
        let baselineWrites = harness.decisions.writes.count  // the allow(session) for r1

        // Exact pair + same generation → answered immediately, no UI.
        await deliver(request(id: "r2", tool: "Bash", target: "rm -rf ./build", expiresAtOffset: 1000), generation: generation, to: harness)
        #expect(harness.coordinator.activePrompt == nil)
        #expect(harness.decisions.writes.count == baselineWrites + 1)
        #expect(harness.decisions.decisions.last?.decision == .allow)
        #expect(harness.decisions.decisions.last?.inReplyTo == "r2")

        // Near-miss on target → NOT matched, enqueued for the user.
        await deliver(request(id: "r3", tool: "Bash", target: "rm -rf ./other", expiresAtOffset: 1000), generation: generation, to: harness)
        #expect(harness.coordinator.activePrompt?.id == "r3")

        harness.coordinator.denyActive()  // clear r3

        // Near-miss on tool → NOT matched, enqueued.
        await deliver(
            request(id: "r4", tool: "Other", target: "rm -rf ./build", expiresAtOffset: 1000), generation: generation, to: harness)
        #expect(harness.coordinator.activePrompt?.id == "r4")
    }

    @Test("a request already past its deadline on arrival is never auto-allowed by a grant")
    func expiredOnArrivalNotAutoAllowedByGrant() async {
        let harness = makeHarness()
        let generation = gen(1)
        await deliver(request(id: "r1", tool: "Bash", target: "rm -rf ./build", expiresAtOffset: 1000), generation: generation, to: harness)
        harness.coordinator.allowActive(scope: .session)
        let baseline = harness.decisions.writes.count

        // A matching request whose helper deadline is already in the past.
        harness.clock.set(Self.epoch.addingTimeInterval(500))
        await deliver(request(id: "r2", tool: "Bash", target: "rm -rf ./build", expiresAtOffset: 100), generation: generation, to: harness)

        // The grant did NOT shortcut it to allow (deadline wins) — it entered the
        // normal path instead, where it will be denied on the next sweep.
        #expect(harness.decisions.writes.count == baseline)
        #expect(harness.coordinator.activePrompt?.id == "r2")
    }

    // MARK: - Generation transition drains stale pendings

    @Test("a generation change retires the previous generation's pendings locally, no frames to the dead fd")
    func generationChangeDrainsStalePendings() async {
        let harness = makeHarness()
        await deliver(request(id: "r1", target: "t1", expiresAtOffset: 1000), generation: gen(1), to: harness)
        #expect(harness.coordinator.activePrompt?.id == "r1")

        // A new-generation request (re-mint) arrives before any connection-loss
        // callback. r1 (old generation) must be retired without a frame.
        await deliver(request(id: "r2", target: "t2", expiresAtOffset: 1000), generation: gen(2), to: harness)

        #expect(harness.coordinator.activePrompt?.id == "r2")
        #expect(harness.coordinator.queuedCount == 0)
        #expect(harness.decisions.writes.isEmpty)  // nothing written for retired r1
        #expect(!harness.announcements.messages.isEmpty)
    }

    @Test("a generation bump kills session grants — a re-mint requires a fresh decision")
    func generationBumpKillsGrants() async {
        let harness = makeHarness()
        await deliver(request(id: "r1", tool: "Bash", target: "rm -rf ./build", expiresAtOffset: 1000), generation: gen(1), to: harness)
        harness.coordinator.allowActive(scope: .session)
        #expect(harness.coordinator.activePrompt == nil)

        // Same {tool,target} but a NEW generation — the grant must not carry over.
        await deliver(request(id: "r2", tool: "Bash", target: "rm -rf ./build", expiresAtOffset: 1000), generation: gen(2), to: harness)
        #expect(harness.coordinator.activePrompt?.id == "r2")  // enqueued, not auto-allowed
    }

    // MARK: - Return-never-Allow contract

    private nonisolated struct KeyCase: Sendable {
        let key: UInt16
        let modifiers: NSEvent.ModifierFlags
        let focused: Bool
        let expected: BridgePermissionPromptKey.Action?

        init(_ key: UInt16, _ modifiers: NSEvent.ModifierFlags, _ focused: Bool, _ expected: BridgePermissionPromptKey.Action?) {
            self.key = key
            self.modifiers = modifiers
            self.focused = focused
            self.expected = expected
        }
    }

    nonisolated private static let keyCases = [
        KeyCase(53, [], false, nil),
        KeyCase(53, [], true, .deny), KeyCase(36, [], false, nil), KeyCase(76, [], false, nil), KeyCase(49, [], false, nil),
        KeyCase(36, .command, false, nil), KeyCase(0, [], false, nil),
        KeyCase(36, .command, true, .allow), KeyCase(0, [], true, .allow),
        KeyCase(0, .command, true, nil), KeyCase(0, .control, true, nil), KeyCase(0, .option, true, nil),
        KeyCase(0, .shift, true, nil), KeyCase(0, [.control, .option], true, nil),
        KeyCase(36, [], true, nil), KeyCase(76, [], true, nil),
    ]

    @Test("only deliberate focused shortcuts allow permission", arguments: keyCases)
    private func permissionKeyMap(_ scenario: KeyCase) {
        #expect(
            BridgePermissionPromptKey.action(forKeyCode: scenario.key, modifierFlags: scenario.modifiers, focused: scenario.focused)
                == scenario.expected)
    }

    // MARK: - Never-send-after-resolved

    @Test("a decision that lands after the deadline denies (deadline wins) and never double-writes")
    func lateDecisionAfterDeadlineDeniesAndNeverDoubleWrites() async {
        let harness = makeHarness()
        await deliver(request(id: "r1", expiresAtOffset: 30), generation: gen(1), to: harness)

        // Move past the deadline WITHOUT firing the timer, then the user clicks
        // Allow: A4's deadline-wins relabel forces a deny + timeout announce.
        harness.clock.set(Self.epoch.addingTimeInterval(40))
        harness.coordinator.allowActive()

        #expect(harness.decisions.decisions.count == 1)
        #expect(harness.decisions.decisions.first?.decision == .deny)  // NOT allow
        #expect(!harness.announcements.messages.isEmpty)
        #expect(harness.coordinator.activePrompt == nil)

        // A second decision (or a late timer sweep) writes nothing more.
        harness.coordinator.allowActive()
        harness.coordinator.processExpirations()
        #expect(harness.decisions.decisions.count == 1)
    }

    // MARK: - Connection loss

    @Test("connection loss default-denies pendings locally with no frames to the dead connection")
    func connectionLossDefaultDeniesWithoutWriting() async {
        let harness = makeHarness()
        let generation = gen(1)
        await deliver(request(id: "r1", target: "t1", expiresAtOffset: 1000), generation: generation, to: harness)
        await deliver(request(id: "r2", target: "t2", expiresAtOffset: 1000), generation: generation, to: harness)
        #expect(harness.coordinator.queuedCount == 1)

        harness.coordinator.handleConnectionLost()

        #expect(harness.decisions.writes.isEmpty)  // nothing sent to the dead fd
        #expect(harness.coordinator.activePrompt == nil)
        #expect(harness.coordinator.queuedCount == 0)
        #expect(!harness.announcements.messages.isEmpty)
    }

    // MARK: - Generation tagging

    @Test("a decision is written with the request's own connection generation")
    func decisionCarriesRequestGeneration() async {
        let harness = makeHarness()
        let generation = gen(7)
        await deliver(request(id: "r1", expiresAtOffset: 1000), generation: generation, to: harness)
        harness.coordinator.denyActive()
        #expect(harness.decisions.writes.first?.generation == generation)
    }

    // MARK: - UI-level accessibility

    @Test("the banner accessibility label carries the full target even when display would elide it")
    func accessibilityLabelCarriesFullTarget() {
        let longTarget = String(repeating: "rm -rf /very/long/path/segment ", count: 8)
        let label = BridgePermissionPromptView.accessibilityLabel(
            tool: "Bash",
            target: longTarget,
            summary: "Delete build directory",
            queuedCount: 2
        )
        #expect(label.contains(longTarget))  // full, untruncated
        #expect(label.contains("Bash"))
        #expect(label.contains("Delete build directory"))
    }

    @Test(
        "spoof detection and accessible warning agree",
        arguments: [
            ("rm -rf ./build", "Delete build directory", false),
            ("кот", nil, false), ("cat /etc/pаsswd", nil, true), ("ls", "Reаd files", true),
            ("rm -rf ./build", nil, false),
        ])
    func spoofWarning(target: String, summary: String?, suspicious: Bool) {
        #expect(BridgePermissionPromptView.hasSuspiciousText(tool: "Bash", target: target, summary: summary) == suspicious)
        let label = BridgePermissionPromptView.accessibilityLabel(tool: "Bash", target: target, summary: summary, queuedCount: 0)
        #expect(label.contains("disguised") == suspicious)
    }

    private func makePromptWindow(frame: CGRect) -> NSWindow {
        NSWindow(
            contentRect: frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
    }

    @Test("prompt disappearance clears focus and restores the terminal responder")
    func promptDisappearanceRestoresTerminalResponder() async {
        let harness = makeHarness()
        await deliver(request(id: "r1", expiresAtOffset: 1000), generation: gen(1), to: harness)
        await deliver(request(id: "r2", expiresAtOffset: 1000), generation: gen(1), to: harness)

        let frame = CGRect(x: 0, y: 0, width: 640, height: 360)
        let terminal = PermissionPromptTestResponder(frame: frame)
        let window = makePromptWindow(frame: frame)
        let root = NSView(frame: frame)
        root.addSubview(terminal)
        var handoffCount = 0
        let host = NSHostingController(
            rootView: BridgePermissionPromptView(coordinator: harness.coordinator) {
                handoffCount += 1
                window.makeFirstResponder(terminal)
            }
        )
        host.view.frame = root.bounds
        root.addSubview(host.view)
        window.contentView = root

        #expect(window.makeFirstResponder(terminal))
        #expect(
            await waitUntil {
                window.layoutIfNeeded()
                return host.view.window === window
            })
        harness.coordinator.requestFocus()
        harness.coordinator.denyActive()
        #expect(
            await waitUntil {
                window.layoutIfNeeded()
                return handoffCount == 1
            })

        #expect(harness.coordinator.activePrompt?.id == "r2")
        #expect(!harness.coordinator.promptFocused)
        #expect(handoffCount == 1)
        #expect(window.firstResponder === terminal)

        harness.clock.advance(by: BridgeTunables.permissionDecisionArmDelay)
        harness.coordinator.denyActive()
        #expect(
            await waitUntil {
                window.layoutIfNeeded()
                return harness.coordinator.activePrompt == nil
            })
        window.layoutIfNeeded()
        // r2's banner never owned focus, so its resolution must NOT hand off a
        // second time — and must not steal the responder from the terminal.
        #expect(handoffCount == 1)
        #expect(harness.coordinator.activePrompt == nil)
        #expect(window.firstResponder === terminal)
    }

}

@MainActor
private final class PermissionPromptTestResponder: NSView {
    override var acceptsFirstResponder: Bool { true }
}
