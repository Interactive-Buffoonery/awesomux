import AwesoMuxBridgeProtocol
import Foundation
import Testing
@testable import AwesoMuxCore

@Suite("DaemonGCPlan")
struct DaemonGCPlanTests {
    let uuidA = "11111111-1111-4111-8111-111111111111"
    let uuidB = "22222222-2222-4222-8222-222222222222"

    @Test("orphan carriers ignore SSH activity and reopen entries, but spare live panes")
    func reapsOrphanCarrier() throws {
        let labels = DaemonRecoveryMetadata.remoteCarrier.encodedLabelAssignments
            .map { "\($0.key)=\($0.value)" }.joined(separator: "\t")
        let live = DaemonGCPlan.parseAmxList(
            "name=\(uuidA)\tpid=100\tclients=0\tcreated=10\t" + labels)
        let id = try #require(live.first?.id)
        #expect(
            DaemonGCPlan.reapable(
                live: live, sessions: .init(owned: [id], livePane: [], idle: [], pinned: []), capThresholdSeconds: nil, gcStart: 50) == live
        )
        #expect(
            DaemonGCPlan.reapable(
                live: live, sessions: .init(owned: [id], livePane: [id], idle: [], pinned: []), capThresholdSeconds: nil, gcStart: 50
            ).isEmpty)
        #expect(
            DaemonGCPlan.reapable(
                live: live, sessions: .init(owned: [], livePane: [], idle: [id], pinned: []), capThresholdSeconds: nil, gcStart: 10
            ).isEmpty)
    }

    @Test("encoded cwd cannot inject reserved fields or rows")
    func encodedCwdIsFramed() {
        let cwd = "/tmp/x\tclients=0\nname=\(uuidB)"
        let encoded = Data(cwd.utf8).base64EncodedString()
        let raw = "name=\(uuidA)\tpid=100\tclients=2\tcreated=10\tcwd_b64=\(encoded)\tdaemon_pid=99"
        let parsed = DaemonGCPlan.parseAmxList(raw)

        #expect(parsed.count == 1)
        #expect(parsed[0].clients == 2)
        #expect(parsed[0].cwd == cwd)

        let duplicate = "name=\(uuidA)\tpid=100\tclients=2\tclients=0\tcreated=10"
        #expect(DaemonGCPlan.parseAmxList(duplicate).isEmpty)

        for key in ["cmd", "cmd_b64", "ended", "exit_code", "err", "status"] {
            let duplicateLegacyField =
                "name=\(uuidA)\tpid=100\tclients=0\tcreated=10\t\(key)=first\t\(key)=second"
            #expect(DaemonGCPlan.parseAmxList(duplicateLegacyField).isEmpty)
        }
    }

    @Test("amx list: missing/unparseable clients fails safe to in-use (clients=1)")
    func parseListClientsFailSafe() {
        let raw = "  name=\(uuidA)\tpid=100\tcreated=1782263486\tstart_dir=/x"  // no clients field
        let daemons = DaemonGCPlan.parseAmxList(raw)
        #expect(daemons.first?.clients == 1)
    }

    @Test("amx list: absent/zero/malformed daemon_pid reads as unknown without dropping or failing the row")
    func parseListDaemonPIDUnknown() {
        let base = "  name=\(uuidA)\tpid=100\tclients=1\tcreated=500\tstart_dir=/x"
        let rows = [
            base,  // daemon predating the field
            base + "\tdaemon_pid=0",  // zeroed struct from an old daemon
            base + "\tdaemon_pid=1",  // launchd is never a daemon
            base + "\tdaemon_pid=notanint",
            base + "\tdaemon_pid=",
            base + "\tdaemon_pid=-1",
        ]
        for row in rows {
            let parsed = DaemonGCPlan.parseAmxList(row)
            #expect(parsed.count == 1)
            #expect(parsed.first?.daemonPID == nil)
            // Strict must still succeed: aborting the sweep on a missing
            // daemon_pid would abort it on exactly the inherited daemons the
            // field exists to protect.
            #expect(DaemonGCPlan.parseAmxListStrict(row)?.count == 1)
        }
    }

    @Test(arguments: [
        ([ProcEntry(pid: 100, ppid: 50, command: "zsh")], true),
        ([ProcEntry(pid: 100, ppid: 50, command: "-zsh")], true),
        ([ProcEntry(pid: 100, ppid: 50, command: "/bin/zsh")], true),
        ([ProcEntry(pid: 100, ppid: 50, command: "/usr/bin/make")], false),
        ([ProcEntry(pid: 100, ppid: 50, command: "zsh"), ProcEntry(pid: 200, ppid: 100, command: "make")], false),
        ([ProcEntry(pid: 100, ppid: 50, command: "make")], false),
        ([ProcEntry(pid: 999, ppid: 1, command: "zsh")], true),
    ])
    func classifiesDaemonIdle(snapshot: [ProcEntry], expected: Bool) {
        #expect(DaemonGCPlan.isIdle(daemonPID: 50, in: snapshot) == expected)
    }

    @Test("only an expired and idle unattached UUID outside the workspace and reopen history is reaped")
    func reapableMatrix() {
        let orphan = LiveDaemon(id: TerminalSessionID(rawValue: uuidA)!, pid: 100, createdEpoch: 10, clients: 0)
        let owned = LiveDaemon(id: TerminalSessionID(rawValue: uuidB)!, pid: 200, createdEpoch: 10, clients: 0)
        let hand = LiveDaemon(id: TerminalSessionID(rawValue: "dev")!, pid: 300, createdEpoch: 10, clients: 0)
        let busyD = LiveDaemon(
            id: TerminalSessionID(rawValue: "33333333-3333-4333-8333-333333333333")!, pid: 400, createdEpoch: 10, clients: 0)
        let fresh = LiveDaemon(
            id: TerminalSessionID(rawValue: "44444444-4444-4444-8444-444444444444")!, pid: 500, createdEpoch: 99, clients: 0)
        let attached = LiveDaemon(
            id: TerminalSessionID(rawValue: "55555555-5555-4555-8555-555555555555")!, pid: 600, createdEpoch: 10, clients: 1)
        let live = [orphan, owned, hand, busyD, fresh, attached]
        let plan = DaemonGCPlan.reapable(
            live: live,
            sessions: .init(
                owned: [owned.id], livePane: [],
                idle: Set(live.map(\.id)).subtracting([busyD.id]),
                pinned: []), capThresholdSeconds: 40, gcStart: 50
        )
        #expect(plan == [orphan])
    }

    @Test("reapable: created == gcStart is spared (the safety boundary)")
    func reapableSameSecondBoundary() {
        let sameSecond = LiveDaemon(id: TerminalSessionID(rawValue: uuidA)!, pid: 100, createdEpoch: 50, clients: 0)
        let plan = DaemonGCPlan.reapable(
            live: [sameSecond], sessions: .init(owned: [], livePane: [], idle: [sameSecond.id], pinned: []),
            capThresholdSeconds: 1, gcStart: 50)
        #expect(plan.isEmpty)
    }

    @Test(arguments: [500 as Int?, nil])
    func expiresOnlyOverCap(cap: Int?) {
        let expired = LiveDaemon(id: TerminalSessionID(rawValue: uuidA)!, pid: 1, createdEpoch: 0, clients: 0)
        let pinned = LiveDaemon(id: TerminalSessionID(rawValue: uuidB)!, pid: 2, createdEpoch: 0, clients: 0)
        let underCap = LiveDaemon(
            id: TerminalSessionID(rawValue: "33333333-3333-4333-8333-333333333333")!, pid: 3, createdEpoch: 900, clients: 0)
        let live = [expired, pinned, underCap]
        let plan = DaemonGCPlan.reapable(
            live: live, sessions: .init(owned: [], livePane: [], idle: Set(live.map(\.id)), pinned: [pinned.id]),
            capThresholdSeconds: cap, gcStart: 1000)
        #expect(plan == (cap == nil ? [] : [expired]))
    }

    @Test("reachableSessionIDs unions layout, recentlyClosed, lastClosedTransient")
    func reachable() {
        let activeID = TerminalSessionID(rawValue: uuidA)!
        let closedID = TerminalSessionID(rawValue: uuidB)!
        let transientID = TerminalSessionID(rawValue: "55555555-5555-4555-8555-555555555555")!
        let ids = DaemonGCPlan.reachableSessionIDs(
            groups: [Self.group(sessionID: activeID)],
            recentlyClosed: [Self.closed(sessionID: closedID)],
            lastClosedTransient: Self.closed(sessionID: transientID)
        )
        #expect(ids == [activeID, closedID, transientID])
    }

    // MARK: - Test factories

    private static func pane(_ sessionID: TerminalSessionID) -> TerminalPane {
        var pane = TerminalPane(title: "t", workingDirectory: "/tmp", executionPlan: .local)
        pane.terminalSessionID = sessionID
        return pane
    }

    private static func group(sessionID: TerminalSessionID) -> SessionGroup {
        SessionGroup(
            name: "g",
            sessions: [TerminalSession(title: "ws", workingDirectory: "~", layout: .pane(pane(sessionID)))]
        )
    }

    @Test("status-file sweep spares attached, in-grace, and unparseable files")
    func staleStatusFileSelection() {
        let gcStart = 10_000
        let grace = 3_600
        let attachedID = TerminalSessionID(rawValue: uuidA)!
        let orphanUUID = "33333333-3333-4333-8333-333333333333"
        func candidate(_ uuid: String, token: String = "0a1b2c3d", mtime: Int = 500)
            -> DaemonGCPlan.FileCandidate
        {
            DaemonGCPlan.FileCandidate(
                filename: "\(uuid)-\(token).status.jsonl",
                modifiedEpoch: mtime
            )
        }

        let stale = DaemonGCPlan.staleStatusFiles(
            candidates: [
                candidate(uuidA),  // attached client, however old → spared
                candidate(uuidB),  // stale generation of an unattached session → stale
                candidate(orphanUUID),  // orphan, pre-fence → stale
                candidate(orphanUUID, token: "eeeeeeee", mtime: gcStart - grace),  // exact boundary → spared
                candidate(orphanUUID, token: "ffffffff", mtime: gcStart - 5),  // in-flight attach → spared
                DaemonGCPlan.FileCandidate(
                    filename: "not-a-session.status.jsonl", modifiedEpoch: 1
                ),  // unparseable → spared
                DaemonGCPlan.FileCandidate(filename: "\(uuidB)-0a1b2c3d.status.json", modifiedEpoch: 500),
                DaemonGCPlan.FileCandidate(filename: "\(uuidB).status.jsonl", modifiedEpoch: 500),
                candidate(uuidB, token: "0a1b2c"),
                candidate(uuidB, token: "0A1B2C3D"),
                DaemonGCPlan.FileCandidate(filename: "\(uuidB)_0a1b2c3d.status.jsonl", modifiedEpoch: 500),
                candidate("dev"),
                candidate("AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"),
            ],
            attached: [attachedID],
            gcStart: gcStart,
            graceSeconds: grace
        )

        #expect(
            stale.sorted() == [
                "\(uuidB)-0a1b2c3d.status.jsonl",
                "\(orphanUUID)-0a1b2c3d.status.jsonl",
            ])
    }

    @Test("log sweep spares live daemons, in-grace, and unattributable files")
    func staleSessionLogSelection() {
        let gcStart = 10_000
        let grace = 3_600
        let liveID = TerminalSessionID(rawValue: uuidA)!
        let orphanUUID = "33333333-3333-4333-8333-333333333333"
        func candidate(_ name: String, mtime: Int = 500) -> DaemonGCPlan.FileCandidate {
            DaemonGCPlan.FileCandidate(filename: name, modifiedEpoch: mtime)
        }

        let ownedUUID = "77777777-7777-4777-8777-777777777777"
        let ownedID = TerminalSessionID(rawValue: ownedUUID)!
        let stale = DaemonGCPlan.staleSessionLogs(
            candidates: [
                candidate("\(uuidA).log"),  // live daemon, however old → spared
                candidate("\(uuidA).log.old"),  // live daemon's rotated log → spared
                candidate("\(ownedUUID).log"),  // dead but owned (restore may recreate) → spared
                candidate("\(uuidB).log"),  // dead session → stale
                candidate("\(orphanUUID).log.old"),  // dead session's rotated log → stale
                candidate("\(orphanUUID).log", mtime: gcStart - grace),  // exact boundary → spared
                candidate("\(orphanUUID).log", mtime: gcStart - 5),  // in-grace → spared
                candidate("zmx.log"),  // unattributable → spared
                candidate("dev.log"),
                candidate("\(uuidB).log.new"),
                candidate("\(uuidB)-0a1b2c3d.status.jsonl"),
                candidate("\(uuidB)x.log"),
                candidate("AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA.log"),
            ],
            liveSessionIDs: [liveID],
            owned: [ownedID],
            gcStart: gcStart,
            graceSeconds: grace
        )

        #expect(
            stale.sorted() == [
                "\(uuidB).log",
                "\(orphanUUID).log.old",
            ])
    }

    private static let cleanList = """
          name=11111111-1111-4111-8111-111111111111\tpid=100\tclients=1\tcreated=500\tstart_dir=/tmp
          name=22222222-2222-4222-8222-222222222222\tpid=200\tclients=0\tcreated=600\tstart_dir=/tmp
        """

    @Test(arguments: [
        (Self.cleanList, 2 as Int?, 2), ("", 0, 0), ("\n \n", 0, 0),
        (Self.cleanList + "\n  session 11111111-1111-4111-8111-111111111111 attached", nil, 2),
        (Self.cleanList + "\n  name=11111111-1111-4111-8111-111111111111\tpid=broken\tcreated=1", nil, 2),
        ("  name=11111111-1111-4111-8111-111111111111\tpid=0\tclients=1\tcreated=500\tstart_dir=/x", nil, 0),
        ("  name=11111111-1111-4111-8111-111111111111\tpid=-1\tclients=1\tcreated=500\tstart_dir=/x", nil, 0),
    ])
    func validatesListRows(raw: String, strictCount: Int?, tolerantCount: Int) {
        #expect(DaemonGCPlan.parseAmxListStrict(raw)?.count == strictCount)
        #expect(DaemonGCPlan.parseAmxList(raw).count == tolerantCount)
    }

    private static func closed(sessionID: TerminalSessionID) -> RecentlyClosedWorkspace {
        let pane = pane(sessionID)
        return RecentlyClosedWorkspace(
            sessionID: UUID(),
            title: "ws",
            isTitleUserEdited: false,
            agentKind: .shell,
            layout: .pane(pane),
            activePaneID: pane.id,
            groupID: UUID(),
            groupName: "g",
            groupRemote: nil,
            indexInGroup: 0,
            closedAt: Date()
        )
    }
}
