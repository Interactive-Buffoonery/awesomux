import Testing
@testable import AwesoMuxCore

@Suite("BridgeSessionEndPolicy")
struct BridgeSessionEndPolicyTests {
    private struct SessionEndCase {
        let reason: String?
        let enabled: Bool
        let remote: Bool
        let exitCode: Int?
        let attempts: Int
        let expected: String
    }

    @Test(arguments: [
        SessionEndCase(reason: nil as String?, enabled: true, remote: false, exitCode: nil as Int?, attempts: 0, expected: "respawnFresh"),
        SessionEndCase(reason: "unknown", enabled: true, remote: false, exitCode: nil, attempts: 0, expected: "respawnFresh"),
        SessionEndCase(reason: "shellExit", enabled: true, remote: false, exitCode: nil, attempts: 0, expected: "markExited"),
        SessionEndCase(reason: "shellExit", enabled: true, remote: true, exitCode: 0, attempts: 0, expected: "markExited"),
        SessionEndCase(reason: "shellExit", enabled: true, remote: true, exitCode: 255, attempts: 0, expected: "error"),
        SessionEndCase(reason: "shellExit", enabled: true, remote: true, exitCode: 1, attempts: 0, expected: "markExited"),
        SessionEndCase(reason: "shellExit", enabled: true, remote: true, exitCode: nil, attempts: 0, expected: "error"),
        SessionEndCase(reason: "shellExit", enabled: true, remote: false, exitCode: 255, attempts: 0, expected: "markExited"),
        SessionEndCase(reason: "daemonDied", enabled: true, remote: false, exitCode: nil, attempts: 0, expected: "respawnFresh"),
        SessionEndCase(reason: "detached", enabled: true, remote: false, exitCode: nil, attempts: 0, expected: "reconnect"),
        SessionEndCase(reason: "daemonDied", enabled: true, remote: false, exitCode: nil, attempts: 3, expected: "error"),
        SessionEndCase(reason: "daemonDied", enabled: false, remote: false, exitCode: nil, attempts: 0, expected: "markExited"),
        SessionEndCase(reason: "daemonDied", enabled: false, remote: true, exitCode: nil, attempts: 0, expected: "error"),
    ])
    private func sessionEndDecision(scenario: SessionEndCase) throws {
        let reason = scenario.reason
        let enabled = scenario.enabled
        let remote = scenario.remote
        let exitCode = scenario.exitCode
        let attempts = scenario.attempts
        let expected = scenario.expected
        let reasons: [String: SessionEndReason] = [
            "unknown": .unknown, "shellExit": .shellExit, "daemonDied": .daemonDied, "detached": .detached,
        ]
        let endReason = try reason.map { try #require(reasons[$0]) }
        let commands: [String: BridgeSessionEndCommand] = [
            "respawnFresh": .respawnFresh, "markExited": .markExited, "reconnect": .reconnect, "error": .error,
        ]
        let command = try #require(commands[expected])
        #expect(
            BridgeSessionEndPolicy.decide(
                reason: endReason, bridgeEnabled: enabled,
                isRemote: remote, exitCode: exitCode, respawnAttempts: attempts, maxAttempts: 3) == command)
    }
}
