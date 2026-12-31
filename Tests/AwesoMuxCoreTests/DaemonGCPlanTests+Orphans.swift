import AwesoMuxBridgeProtocol
import Foundation
import Testing
@testable import AwesoMuxCore

extension DaemonGCPlanTests {
    // MARK: - Orphan attach client GC (#183)

    /// `amx list` row for a daemon whose forkpty shell child is `shellPID`.
    private func listedDaemon(shellPID: Int32, daemonPID: Int32? = nil) -> LiveDaemon {
        LiveDaemon(
            id: TerminalSessionID(rawValue: uuidA)!, pid: shellPID, createdEpoch: 10, clients: 1,
            daemonPID: daemonPID)
    }

    @Test(arguments: [
        (false, [ProcEntry]()),
        (false, [ProcEntry(pid: 69207, ppid: 1, command: "-zsh")]),
        (true, []),
    ])
    func unresolvedDaemonPIDAbortsUnion(includeResolvable: Bool, snapshot: [ProcEntry]) {
        var live = [listedDaemon(shellPID: 69207)]
        if includeResolvable {
            live.insert(
                LiveDaemon(
                    id: TerminalSessionID(rawValue: uuidB)!, pid: 100,
                    createdEpoch: 10, clients: 1, daemonPID: 99), at: 0)
        }
        #expect(DaemonGCPlan.liveDaemonPIDs(live: live, snapshot: snapshot) == nil)
    }

    @Test("regression: a daemon inherited from the previous app run is never an orphan-attach candidate")
    func inheritedDaemonIsNeverAnOrphanCandidate() throws {
        // Verified live: `amx list` publishes pid=69207, which is `-zsh`; its
        // parent 69206 is the daemon. The daemon forks without exec'ing, so it
        // still carries its client's `amx attach <uuid>` argv, and its client
        // died with the previous app run, so it is reparented to launchd.
        let listed = listedDaemon(shellPID: 69207)
        let snapshot = [
            ProcEntry(pid: 69206, ppid: 1, command: "/Applications/awesoMux.app/Contents/MacOS/amx"),
            ProcEntry(pid: 69207, ppid: 69206, command: "-zsh"),
        ]
        let daemonPIDs = try #require(DaemonGCPlan.liveDaemonPIDs(live: [listed], snapshot: snapshot))
        #expect(
            DaemonGCPlan.candidateOrphanAttachPIDs(
                snapshot: snapshot, daemonPIDs: daemonPIDs, executableName: "amx"
            ).isEmpty)

        // The shipped bug, pinned: fencing on the listed pids alone selects the
        // daemon itself for SIGTERM.
        #expect(
            DaemonGCPlan.candidateOrphanAttachPIDs(
                snapshot: snapshot, daemonPIDs: Set([listed].map(\.pid)), executableName: "amx"
            ) == [69206])

        // The confirm pass must reach the same verdict from its own inputs.
        let sample = DaemonGCPlan.AttachProcessSample(
            pid: 69206, ppid: 1, etimeSeconds: 7200,
            argv0: "/Applications/awesoMux.app/Contents/MacOS/amx", subcommand: "attach",
            sessionArgument: uuidA)
        #expect(
            DaemonGCPlan.confirmedOrphanAttachSamples(
                samples: [sample], daemonPIDs: daemonPIDs, executableName: "amx",
                localSessionSockets: [uuidA]
            ).map(\.pid).isEmpty)
    }

    @Test(
        "orphan shortlist preserves exclusions and ordering",
        arguments: ["alongsideLiveDaemon", "otherCommand", "parented", "empty", "ordered"])
    func genuineOrphanStillReapedAlongsideLiveDaemon(scenario: String) throws {
        let listed = listedDaemon(shellPID: 69207, daemonPID: 69206)
        let snapshot = [
            ProcEntry(pid: 69206, ppid: 1, command: "amx"),  // live daemon
            ProcEntry(pid: 69207, ppid: 69206, command: "-zsh"),
            ProcEntry(pid: 800, ppid: 1, command: "amx"),  // leaked client (#183)
        ]
        let daemonPIDs = try #require(DaemonGCPlan.liveDaemonPIDs(live: [listed], snapshot: snapshot))
        let candidates: [ProcEntry]
        let expected: [Int32]
        switch scenario {
        case "otherCommand":
            candidates = [ProcEntry(pid: 500, ppid: 1, command: "sleep")]
            expected = []
        case "parented":
            candidates = [ProcEntry(pid: 500, ppid: 42, command: "amx")]
            expected = []
        case "empty":
            candidates = []
            expected = []
        case "ordered":
            candidates = [ProcEntry(pid: 700, ppid: 1, command: "amx"), ProcEntry(pid: 500, ppid: 1, command: "amx")]
            expected = [500, 700]
        default:
            candidates = snapshot
            expected = [800]
        }
        #expect(
            DaemonGCPlan.candidateOrphanAttachPIDs(
                snapshot: candidates, daemonPIDs: daemonPIDs, executableName: "amx") == expected)

        let orphan = DaemonGCPlan.AttachProcessSample(
            pid: 800, ppid: 1, etimeSeconds: 3600, argv0: "amx", subcommand: "attach",
            sessionArgument: uuidB)
        #expect(
            DaemonGCPlan.confirmedOrphanAttachSamples(
                samples: [orphan], daemonPIDs: daemonPIDs, executableName: "amx",
                localSessionSockets: [uuidB]
            ).map(\.pid) == [800])
    }

    @Test("regression INT-914: a sister profile's reattached daemon is never a confirmed orphan, even orphaned and UUID-shaped")
    func crossProfileInheritedDaemonIsNeverConfirmed() {
        // INT-914. A foreign profile's app relaunched and re-attached its
        // sessions minutes earlier, so its daemons keep argv `amx attach
        // <uuid>` while orphaned at ppid == 1 — identical to #183's leaked
        // own-profile client in every process-table fence. `daemonPIDs` cannot
        // spare them: it is built from THIS profile's `amx list` only. Their
        // sockets live in the foreign profile's dir, so absence from
        // `localSessionSockets` is what must spare them.
        let inheritedForeignDaemon = DaemonGCPlan.AttachProcessSample(
            pid: 900, ppid: 1, etimeSeconds: 7200,
            argv0: "/Applications/awesoMux.app/Contents/MacOS/amx", subcommand: "attach",
            sessionArgument: uuidA)
        let orphanedForeignClient = DaemonGCPlan.AttachProcessSample(
            pid: 901, ppid: 1, etimeSeconds: 3600,
            argv0: "/Users/x/dist/awesoMux.app/Contents/MacOS/amx", subcommand: "attach",
            sessionArgument: uuidB)
        #expect(
            DaemonGCPlan.confirmedOrphanAttachSamples(
                samples: [inheritedForeignDaemon, orphanedForeignClient],
                daemonPIDs: [], executableName: "amx",
                localSessionSockets: []
            ).map(\.pid).isEmpty)
    }

    @Test("regression guard INT-914: an own-profile orphan keeps being confirmed when its session socket is local")
    func ownProfileOrphanStillConfirmedAlongsideForeign() {
        // Same inputs as the incident, but the own-profile client's session
        // socket sits in the launching profile's dir — killing it stays the
        // entire point of #183. Only the foreign sibling is spared.
        let ownOrphan = DaemonGCPlan.AttachProcessSample(
            pid: 800, ppid: 1, etimeSeconds: 3600, argv0: "amx", subcommand: "attach",
            sessionArgument: uuidA)
        let foreignOrphan = DaemonGCPlan.AttachProcessSample(
            pid: 900, ppid: 1, etimeSeconds: 3600, argv0: "amx", subcommand: "attach",
            sessionArgument: uuidB)
        #expect(
            DaemonGCPlan.confirmedOrphanAttachSamples(
                samples: [ownOrphan, foreignOrphan], daemonPIDs: [], executableName: "amx",
                localSessionSockets: [uuidA]
            ).map(\.pid) == [800])
    }

    @Test("etime parser: bare seconds, minutes:seconds, hours, and day-prefixed forms")
    func etimeParsing() {
        #expect(DaemonGCPlan.parseEtimeSeconds("00:01") == 1)
        #expect(DaemonGCPlan.parseEtimeSeconds("01:02") == 62)
        #expect(DaemonGCPlan.parseEtimeSeconds("01:02:03") == 3723)
        #expect(DaemonGCPlan.parseEtimeSeconds("05-22:03:16") == 5 * 86400 + 22 * 3600 + 3 * 60 + 16)
        #expect(DaemonGCPlan.parseEtimeSeconds("") == nil)
        #expect(DaemonGCPlan.parseEtimeSeconds("garbage") == nil)
    }

    @Test("attach process sample parser: pid/ppid/etime fixed, args tail preserved with its own spaces")
    func attachProcessSampleParsing() {
        let raw = " 500     1 05-22:03:16 /Applications/awesoMux.app/Contents/MacOS/amx attach \(uuidA)\n"
        let samples = DaemonGCPlan.parseAttachProcessSamples(raw)
        #expect(samples.count == 1)
        #expect(samples[0].pid == 500)
        #expect(samples[0].ppid == 1)
        #expect(samples[0].etimeSeconds == 5 * 86400 + 22 * 3600 + 3 * 60 + 16)
        #expect(samples[0].argv0 == "/Applications/awesoMux.app/Contents/MacOS/amx")
        #expect(samples[0].subcommand == "attach")
        #expect(samples[0].sessionArgument == uuidA)
    }

    private struct OrphanCase {
        let argv0: String
        let subcommand: String
        let session: String?
        let parent: Int32
        let age: Int
        let knownDaemon: Bool
        let expected: Bool
    }

    @Test(arguments: [
        OrphanCase(
            argv0: "/opt/amx", subcommand: "attach", session: "11111111-1111-4111-8111-111111111111" as String?, parent: 1 as Int32,
            age: 3600, knownDaemon: false, expected: true),
        OrphanCase(argv0: "amx", subcommand: "list", session: nil, parent: 1, age: 3600, knownDaemon: false, expected: false),
        OrphanCase(
            argv0: "amx", subcommand: "attach", session: "11111111-1111-4111-8111-111111111111", parent: 1, age: 1, knownDaemon: false,
            expected: false),
        OrphanCase(
            argv0: "amx", subcommand: "attach", session: "11111111-1111-4111-8111-111111111111", parent: 1, age: 3600, knownDaemon: true,
            expected: false),
        OrphanCase(
            argv0: "amx", subcommand: "attach", session: "11111111-1111-4111-8111-111111111111", parent: 42, age: 3600, knownDaemon: false,
            expected: false),
        OrphanCase(argv0: "amx", subcommand: "attach", session: "dev", parent: 1, age: 3600, knownDaemon: false, expected: false),
        OrphanCase(argv0: "amx", subcommand: "attach", session: nil, parent: 1, age: 3600, knownDaemon: false, expected: false),
    ])
    private func confirmsOnlyFencedOrphan(scenario: OrphanCase) {
        let argv0 = scenario.argv0
        let subcommand = scenario.subcommand
        let session = scenario.session
        let parent = scenario.parent
        let age = scenario.age
        let knownDaemon = scenario.knownDaemon
        let expected = scenario.expected
        let sample = DaemonGCPlan.AttachProcessSample(
            pid: 500, ppid: parent, etimeSeconds: age,
            argv0: argv0, subcommand: subcommand, sessionArgument: session)
        let sockets: Set<String> = subcommand == "attach" ? [session ?? uuidA] : []
        #expect(
            DaemonGCPlan.confirmedOrphanAttachSamples(
                samples: [sample],
                daemonPIDs: knownDaemon ? [500] : [], executableName: "amx", localSessionSockets: sockets
            ).map(\.pid)
                == (expected ? [500] : []))
    }
}
