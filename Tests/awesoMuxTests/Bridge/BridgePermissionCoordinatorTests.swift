import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

/// Verifies the app-side twin (`BridgePermissionCoordinator`) enforces the
/// permission-lifecycle policy the spec makes app-authoritative — cap, local
/// deadline clamp, FIFO with queued clocks, session-grant boundary,
/// generation-tagged writes, never-send-after-resolved, and the accessibility
/// announcements — with spy write/announce seams, an injected clock, and NO
/// live sockets. The A4 invariant core (`BridgePendingRequestMap`) is wrapped,
/// not re-tested here.
@MainActor
@Suite("Bridge permission coordinator")
struct BridgePermissionCoordinatorTests {

    // MARK: - Harness

    /// Fixed epoch so deadline math is exact. All offsets are relative to this.
    static let epoch = Date(timeIntervalSince1970: 1_790_000_000)
    final class DecisionSpy: @unchecked Sendable {
        var writes: [(envelope: BridgeEnvelope, generation: BridgeConnectionActor.Generation)] = []
        var decisions: [PermissionDecision] {
            writes.compactMap {
                if case .permissionDecision(let decision) = $0.envelope.message { return decision }
                return nil
            }
        }
    }

    final class AnnounceSpy: @unchecked Sendable {
        var messages: [String] = []
    }

    struct Harness {
        let coordinator: BridgePermissionCoordinator
        let clock: TestClock
        let decisions: DecisionSpy
        let announcements: AnnounceSpy
    }

    private static let token = "tok-abc"
    private static let session = "sess-uuid"

    func makeHarness(
        permissionEnabled: @escaping @MainActor @Sendable () -> Bool = { true }
    ) -> Harness {
        let clock = TestClock(Self.epoch)
        let decisions = DecisionSpy()
        let announcements = AnnounceSpy()
        let coordinator = BridgePermissionCoordinator(
            expectedToken: Self.token,
            expectedSession: Self.session,
            paneTitle: { "web" },
            paneDescriptor: { nil },
            now: { clock.now },
            sendDecision: { envelope, generation in decisions.writes.append((envelope, generation)) },
            announce: { message, _ in announcements.messages.append(message) },
            permissionEnabled: permissionEnabled,
            // Never auto-fire the timer; tests drive expiry via processExpirations().
            sleep: { _ in try? await Task.sleep(for: .seconds(86_400)) }
        )
        return Harness(coordinator: coordinator, clock: clock, decisions: decisions, announcements: announcements)
    }

    func request(
        id: String,
        tool: String = "Bash",
        target: String = "rm -rf ./build",
        summary: String? = nil,
        expiresAtOffset: TimeInterval
    ) -> BridgeEnvelope {
        BridgeEnvelope(
            token: Self.token,
            session: Self.session,
            id: id,
            ts: Self.epoch.timeIntervalSince1970,
            message: .permissionRequest(
                PermissionRequest(
                    tool: tool,
                    target: target,
                    summary: summary,
                    expiresAt: Self.epoch.addingTimeInterval(expiresAtOffset).timeIntervalSince1970
                )
            )
        )
    }

    func gen(_ raw: UInt64) -> BridgeConnectionActor.Generation {
        BridgeConnectionActor.makeGenerationForTesting(raw)
    }

    func deliver(_ envelope: BridgeEnvelope, generation: BridgeConnectionActor.Generation, to harness: Harness) async {
        await harness.coordinator.frameSink(envelope, generation)
    }

    // MARK: - App-side cap

    @Test("consent field focus preserves deliberate prompt shortcuts until focus leaves")
    func consentFieldFocusPreservesPromptGrant() async {
        let harness = makeHarness()
        await deliver(request(id: "r1", expiresAtOffset: 1000), generation: gen(1), to: harness)
        let monitor = BridgePermissionKeyMonitor()
        defer { monitor.stop() }
        harness.coordinator.requestFocus()

        for region: BridgePermissionPromptFocusRegion in [.banner, .tool, .target, .tool, .banner] {
            monitor.updateFocus(region, coordinator: harness.coordinator)
            #expect(monitor.isMonitoring)
            #expect(harness.coordinator.promptFocused)
            #expect(BridgePermissionPromptKey.action(forKeyCode: 53, focused: harness.coordinator.promptFocused) == .deny)
            #expect(BridgePermissionPromptKey.action(forKeyCode: 36, focused: harness.coordinator.promptFocused) == nil)
            #expect(
                BridgePermissionPromptKey.action(
                    forKeyCode: 36, modifierFlags: .command, focused: harness.coordinator.promptFocused
                ) == .allow)
        }

        monitor.updateFocus(nil, coordinator: harness.coordinator)
        #expect(!monitor.isMonitoring)
        #expect(!harness.coordinator.promptFocused)
        monitor.updateFocus(.target, coordinator: harness.coordinator)
        #expect(!harness.coordinator.promptFocused)
        #expect(BridgePermissionPromptKey.action(forKeyCode: 0, focused: harness.coordinator.promptFocused) == nil)
        #expect(harness.decisions.writes.isEmpty)
    }

    @Test("entering a consent field without a deliberate grant cannot allow the prompt")
    func consentFieldFocusDoesNotCreatePromptGrant() async {
        let harness = makeHarness()
        await deliver(request(id: "r1", expiresAtOffset: 1000), generation: gen(1), to: harness)
        let monitor = BridgePermissionKeyMonitor()
        defer { monitor.stop() }
        monitor.updateFocus(.target, coordinator: harness.coordinator)
        #expect(!harness.coordinator.promptFocused)
        #expect(
            BridgePermissionPromptKey.action(
                forKeyCode: 36, modifierFlags: .command, focused: harness.coordinator.promptFocused
            ) == nil)
        #expect(harness.decisions.writes.isEmpty)
        #expect(harness.coordinator.activePrompt?.id == "r1")
    }

    @Test("app-twin cap denies the 5th request with an immediate deny frame and never enqueues it")
    func appTwinCapDeniesFifth() async {
        let harness = makeHarness()
        let generation = gen(1)
        for index in 1...4 {
            await deliver(request(id: "r\(index)", target: "t\(index)", expiresAtOffset: 1000), generation: generation, to: harness)
        }
        #expect(harness.decisions.writes.isEmpty)  // four admitted, none answered
        #expect(harness.coordinator.activePrompt?.id == "r1")
        #expect(harness.coordinator.queuedCount == 3)

        await deliver(request(id: "r5", target: "t5", expiresAtOffset: 1000), generation: generation, to: harness)

        // The 5th is denied immediately and never enqueued.
        #expect(harness.decisions.writes.count == 1)
        #expect(harness.decisions.decisions.first?.decision == .deny)
        #expect(harness.decisions.decisions.first?.inReplyTo == "r5")
        #expect(harness.coordinator.activePrompt?.id == "r1")
        #expect(harness.coordinator.queuedCount == 3)  // still four pending, UI untouched
        #expect(!harness.announcements.messages.isEmpty)
    }

    // MARK: - Local deadline clamp

    @Test(
        "permission expires at the earlier inclusive deadline",
        arguments: [
            (1000.0, BridgeTunables.permissionTimeoutClamp), (30.0, 30.0),
        ])
    func permissionDeadline(helperDeadline: TimeInterval, deadline: TimeInterval) async {
        let harness = makeHarness()
        await deliver(request(id: "r1", expiresAtOffset: helperDeadline), generation: gen(1), to: harness)
        #expect(harness.coordinator.activePrompt?.id == "r1")
        harness.clock.set(Self.epoch.addingTimeInterval(deadline - 1))
        harness.coordinator.processExpirations()
        #expect(harness.coordinator.activePrompt?.id == "r1")
        #expect(harness.decisions.writes.isEmpty)
        harness.clock.set(Self.epoch.addingTimeInterval(deadline))
        harness.coordinator.processExpirations()
        #expect(harness.coordinator.activePrompt == nil)
        #expect(harness.decisions.decisions.count == 1)
        #expect(harness.decisions.decisions.first?.decision == .deny)
        #expect(!harness.announcements.messages.isEmpty)
    }

    // MARK: - FIFO

    @Test("a queued request can expire before it ever presents; the FIFO advances and announces")
    func queuedRequestExpiresBeforePresentation() async {
        let harness = makeHarness()
        let generation = gen(1)
        await deliver(request(id: "r1", target: "t1", expiresAtOffset: 1000), generation: generation, to: harness)  // active, far deadline
        await deliver(request(id: "r2", target: "t2", expiresAtOffset: 30), generation: generation, to: harness)  // queued, short deadline
        #expect(harness.coordinator.activePrompt?.id == "r1")
        #expect(harness.coordinator.queuedCount == 1)

        // r2 (still queued, never presented) expires.
        harness.clock.set(Self.epoch.addingTimeInterval(30))
        harness.coordinator.processExpirations()

        #expect(harness.coordinator.activePrompt?.id == "r1")  // r1 keeps presenting
        #expect(harness.coordinator.queuedCount == 0)
        #expect(harness.decisions.decisions.contains { $0.inReplyTo == "r2" && $0.decision == .deny })
        #expect(!harness.announcements.messages.isEmpty)
    }

    @Test("the permission switch off fail-closed denies a request with no UI")
    func permissionsOffDeniesWithoutUI() async {
        let harness = makeHarness(permissionEnabled: { false })
        let generation = gen(1)
        await deliver(request(id: "r1", target: "t1", expiresAtOffset: 1000), generation: generation, to: harness)
        // Fail-closed deny frame so the agent unblocks; nothing enqueued in UI.
        #expect(harness.coordinator.activePrompt == nil)
        #expect(harness.decisions.decisions.contains { $0.inReplyTo == "r1" && $0.decision == .deny })
        #expect(harness.coordinator.queuedCount == 0)
    }

    @Test("turning the permission switch off makes an already-visible Allow fail closed")
    func liveSwitchOffDeniesExistingPrompt() async {
        let gate = PermissionGate()
        let harness = makeHarness(permissionEnabled: { gate.enabled })
        await deliver(request(id: "r1", expiresAtOffset: 1000), generation: gen(1), to: harness)
        gate.enabled = false

        harness.coordinator.allowActive()

        #expect(harness.decisions.decisions.first?.decision == .deny)
        #expect(harness.coordinator.activePrompt == nil)
    }

    @Test("an id-bound decision is authoritative only for the prompt it was shown against")
    func idBoundDecisionNoOpsOnStalePrompt() async {
        // Adversarial-review finding (convergent): a second click delivered as
        // the banner re-renders in place must NOT resolve the promoted next
        // prompt the user never saw.
        let harness = makeHarness()
        let generation = gen(1)
        await deliver(request(id: "r1", target: "t1", expiresAtOffset: 1000), generation: generation, to: harness)
        await deliver(request(id: "r2", target: "t2", expiresAtOffset: 1000), generation: generation, to: harness)

        // First click resolves the shown prompt (r1); r2 promotes into place.
        harness.coordinator.allow(id: "r1")
        #expect(harness.coordinator.activePrompt?.id == "r2")

        // A second click still carrying r1's id (the rendered prompt) is now
        // stale — it must NOT resolve r2.
        harness.coordinator.allow(id: "r1")
        #expect(harness.coordinator.activePrompt?.id == "r2")
        #expect(!harness.decisions.decisions.contains { $0.inReplyTo == "r2" })

        // Immediate correctly-bound click for r2 is also blocked by the
        // post-advance arm delay (double-click protection).
        harness.coordinator.allow(id: "r2")
        #expect(!harness.decisions.decisions.contains { $0.inReplyTo == "r2" })

        // After the arm delay, the correctly-bound click for r2 works.
        harness.clock.advance(by: BridgeTunables.permissionDecisionArmDelay)
        harness.coordinator.allow(id: "r2")
        #expect(harness.decisions.decisions.contains { $0.inReplyTo == "r2" && $0.decision == .allow })
        #expect(harness.coordinator.activePrompt == nil)
    }

    @Test("keyboard allow binds to the focused prompt id, not a successor head")
    func keyboardAllowBindsToFocusedPromptID() async {
        let harness = makeHarness()
        let generation = gen(1)
        await deliver(request(id: "r1", target: "t1", expiresAtOffset: 1000), generation: generation, to: harness)
        await deliver(request(id: "r2", target: "t2", expiresAtOffset: 1000), generation: generation, to: harness)
        harness.coordinator.requestFocus()
        #expect(harness.coordinator.promptFocused)

        harness.coordinator.allowActive()
        #expect(harness.decisions.decisions.contains { $0.inReplyTo == "r1" && $0.decision == .allow })
        // Focus does not carry to r2; arm delay also applies.
        #expect(harness.coordinator.promptFocused == false)
        #expect(harness.coordinator.activePrompt?.id == "r2")
        harness.coordinator.allowActive()
        #expect(!harness.decisions.decisions.contains { $0.inReplyTo == "r2" })
    }

    @Test("permission switch off mid-banner drains live prompts with deny frames")
    func permissionsOffDrainsLiveQueue() async {
        let gate = PermissionGate()
        let harness = makeHarness(permissionEnabled: { gate.enabled })
        let generation = gen(1)
        await deliver(request(id: "r1", target: "t1", expiresAtOffset: 1000), generation: generation, to: harness)
        await deliver(request(id: "r2", target: "t2", expiresAtOffset: 1000), generation: generation, to: harness)
        #expect(harness.coordinator.activePrompt?.id == "r1")

        gate.enabled = false
        // Next admit drains the live queue and denies the new request.
        await deliver(request(id: "r3", target: "t3", expiresAtOffset: 1000), generation: generation, to: harness)
        #expect(harness.coordinator.activePrompt == nil)
        #expect(harness.decisions.decisions.count == 3)
        #expect(Set(harness.decisions.decisions.map(\.inReplyTo)) == ["r1", "r2", "r3"])
        #expect(harness.decisions.decisions.allSatisfy { $0.decision == .deny })
    }
}

@MainActor
private final class PermissionGate {
    var enabled = true
}
