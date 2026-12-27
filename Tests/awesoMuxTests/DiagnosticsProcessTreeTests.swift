import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation
import Testing
@testable import awesoMux

@Suite("Diagnostics process tree")
struct DiagnosticsProcessTreeTests {
    @Test("a session group is rooted at the daemon that owns the listed shell", arguments: [nil, 20] as [Int32?])
    func groupsSessionUnderResolvedDaemon(publishedDaemonPID: Int32?) throws {
        let id = try #require(TerminalSessionID(rawValue: "abc123-tree"))
        let rows = [
            Self.row(10, parent: 1, "/Applications/awesoMux.app/Contents/MacOS/awesoMux"),
            Self.row(20, parent: 1, "/Applications/awesoMux.app/Contents/MacOS/amx"),
            Self.row(21, parent: 20, "/bin/zsh"),
            Self.row(22, parent: 21, "/usr/local/bin/claude"),
        ]

        let snapshot = DiagnosticsProcessTree.build(
            rows: rows,
            daemons: [LiveDaemon(id: id, pid: 21, createdEpoch: 0, clients: 1, daemonPID: publishedDaemonPID)],
            owners: [:],
            appPID: 10,
            collectedAt: Date(timeIntervalSince1970: 0)
        )

        let group = try #require(snapshot.groups.first)
        #expect(group.processes.map(\.pid) == [20, 21, 22])
        #expect(group.processes.map(\.kind) == [.daemon, .shell, .agent])
    }

    private static func row(_ pid: Int32, parent: Int32, _ path: String) -> DiagnosticsRawProcess {
        DiagnosticsRawProcess(pid: pid, parentPID: parent, cpuPercent: 0, residentBytes: 0, executablePath: path)
    }
}
