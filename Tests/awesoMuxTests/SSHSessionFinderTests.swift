import AwesoMuxTestSupport
import Foundation
import Testing

@testable import awesoMux

struct SSHSessionFinderTests {
    @Test(arguments: ["banner", "foreign", "hostile", "tabbed-name", "error", "ended", "raw-text", "missing", "malformed"])
    func parsesSessionInventory(scenario: String) throws {
        let output = inventoryOutput(scenario)

        let inventory = SSHSessionInventory.parse(Data(output.utf8))
        if scenario == "missing" || scenario == "malformed" {
            #expect(inventory == nil)
        } else {
            let inventory = try #require(inventory)
            if ["banner", "ended", "raw-text"].contains(scenario) {
                let row = try #require(inventory.sessions.first)
                #expect(inventory.sessions.count == 1)
                #expect(row.name.rawValue == "dev")
                #expect(row.pid == 123)
                #expect(row.created == 10)
                #expect(row.clients == (scenario == "banner" ? 2 : 0))
                #expect(row.cwd == (scenario == "banner" ? "/tmp/a b" : nil))
            } else {
                #expect(inventory.sessions.isEmpty)
                #expect(inventory.skipped == 1)
            }
        }
    }

    private func inventoryOutput(_ scenario: String) -> String {
        let marker = "awesomux-sessions:team-\n"
        let output: String
        switch scenario {
        case "banner":
            output =
                marker + "Welcome!\n" + marker
                + "→ name=team-dev\tpid=123\tclients=2\tcreated=10\tcwd_b64=ZmlsZTovL2hvc3QvdG1wL2ElMjBi\n"
        case "foreign":
            output = marker + "  name=outside\tpid=123\tclients=0\tcreated=10\n"
        case "hostile":
            output = marker + "name=team-dev*\tpid=123\tclients=0\tcreated=10\n"
        case "tabbed-name":
            output = marker + "name=team-dev\terr=notes\tpid=123\tclients=0\tcreated=10\n"
        case "error":
            output = marker + "name=team-dev\terr=Timeout\tstatus=unreachable\n"
        case "ended":
            output = marker + "name=team-dev\tpid=123\tclients=0\tcreated=10\tended=20\tcwd_b64=L3RtcBsg4oCu\n"
        case "raw-text":
            output =
                marker + "name=other\tpid=9\tclients=0\tcreated=1\tstart_dir=/a\tb\tcmd=one\ntwo\n"
                + "name=team-dev\tpid=123\tclients=0\tcreated=10\tstart_dir=/a\terr=b\n"
        case "missing":
            output = "name=team-dev\tpid=123\tclients=0\tcreated=10\n"
        default:
            output = marker + "name=team-dev\tpid=broken\tclients=0\tcreated=10\n"
        }
        return output
    }

    @Test(arguments: ["replaced", "replaced-after-check", "missing-after-check", "unacknowledged", "ended"])
    func reportsEndOutcome(scenario: String) async throws {
        let directory = try TemporaryDirectory(prefix: "ssh-end-session")
        let executable = directory.url.appending(path: "ssh-fixture")
        let killRecord = directory.url.appending(path: "kill-attempt")
        let script = """
            #!/bin/sh
            for command do :; done
            case "$command" in
                *" kill dev"*) : > "$KILL_RECORD"; [ "$SCENARIO" = ended ] && exec echo "killed session team-dev"
                    [ "$SCENARIO" = unacknowledged ] && exit 0
                    [ "$SCENARIO" = missing-after-check ] && exit 1; exit 3 ;;
                *) [ "$SCENARIO" != replaced ] && [ ! -e "$KILL_RECORD" ] &&
                    exec printf 'awesomux-sessions:team-\\nname=team-dev\\tpid=123\\tclients=0\\tcreated=10\\n'
                    case "$SCENARIO" in missing-after-check | unacknowledged | ended) exec printf 'awesomux-sessions:team-\\n' ;; esac
                    printf 'awesomux-sessions:team-\\nname=team-dev\\tpid=456\\tclients=0\\tcreated=20\\n' ;;
            esac
            """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let finder = SSHSessionFinder(
            runner: BoundedCommandRunner(
                executableCandidates: [executable.path],
                environment: ["KILL_RECORD": killRecord.path, "SCENARIO": scenario]
            )
        )
        let original = try #require(
            SSHSessionInventory.parse(
                Data("awesomux-sessions:team-\nname=team-dev\tpid=123\tclients=0\tcreated=10\n".utf8)
            ))
        let session = try #require(original.sessions.first)
        let result = try await finder.end(session, in: original, destination: "fixture")
        #expect(FileManager.default.fileExists(atPath: killRecord.path) == (scenario != "replaced"))
        if ["missing-after-check", "unacknowledged"].contains(scenario) {
            guard case .unconfirmed = result else {
                Issue.record("Expected an unproven kill not to be reported as ended")
                return
            }
            return
        }
        if scenario == "ended" {
            guard case .ended = result else {
                Issue.record("Expected a successful kill to be reported as ended")
                return
            }
            return
        }
        guard case .changed(let fresh) = result else {
            Issue.record("Expected the replacement to be reported as changed")
            return
        }
        #expect(fresh.sessions.first?.pid == 456)
    }
}
