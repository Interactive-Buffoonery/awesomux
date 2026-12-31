import AwesoMuxBridgeProtocol
import Testing
@testable import AwesoMuxCore

@Suite("DaemonReapGuard")
struct DaemonReapGuardTests {
    private static let id = TerminalSessionID(rawValue: "sess-1")!

    private struct ReapCase {
        let lifecycle: DaemonLifecycle
        let pid: Int32?
        let created: Int
        let clients: Int
        let daemonPID: Int32?
        let expected: Bool
    }

    @Test(arguments: [
        ReapCase(
            lifecycle: DaemonLifecycle.abandoned, pid: 100 as Int32?, created: 1_000, clients: 0, daemonPID: 50 as Int32?, expected: true),
        ReapCase(lifecycle: .abandoned, pid: 999, created: 1_000, clients: 0, daemonPID: 50, expected: false),
        ReapCase(lifecycle: .abandoned, pid: 100, created: 2_000, clients: 0, daemonPID: 50, expected: false),
        ReapCase(lifecycle: .abandoned, pid: nil, created: 1_000, clients: 0, daemonPID: 50, expected: false),
        ReapCase(lifecycle: .abandoned, pid: 100, created: 1_000, clients: 1, daemonPID: 50, expected: false),
        ReapCase(lifecycle: .expired, pid: 100, created: 1_000, clients: 1, daemonPID: 50, expected: false),
        ReapCase(lifecycle: .inUseElsewhere, pid: 100, created: 1_000, clients: 1, daemonPID: 50, expected: false),
        ReapCase(lifecycle: .inUseElsewhere, pid: 100, created: 1_000, clients: 0, daemonPID: 50, expected: false),
        ReapCase(lifecycle: .owned, pid: 100, created: 1_000, clients: 2, daemonPID: 50, expected: true),
        ReapCase(lifecycle: .detachedRestorable, pid: 100, created: 1_000, clients: 1, daemonPID: 50, expected: true),
        ReapCase(lifecycle: .owned, pid: 999, created: 1_000, clients: 1, daemonPID: 50, expected: false),
        ReapCase(lifecycle: .owned, pid: 100, created: 1_000, clients: 0, daemonPID: 51, expected: false),
    ])
    private func revalidatesBeforeReaping(scenario: ReapCase) {
        let lifecycle = scenario.lifecycle
        let pid = scenario.pid
        let created = scenario.created
        let clients = scenario.clients
        let daemonPID = scenario.daemonPID
        let expected = scenario.expected
        let target = DaemonReapGuard.Target(
            id: Self.id, pid: 100, daemonPID: 50, createdEpoch: 1_000, lifecycle: lifecycle
        )
        let current = pid.map {
            LiveDaemon(id: Self.id, pid: $0, createdEpoch: created, clients: clients, daemonPID: daemonPID)
        }
        #expect(DaemonReapGuard.mayReap(target: target, current: current) == expected)
    }
}
