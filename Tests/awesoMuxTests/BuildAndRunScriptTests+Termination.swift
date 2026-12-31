import AwesoMuxTestSupport
import Foundation
import Testing

extension BuildAndRunScriptTests {
    enum AppTerminationCase: String, CaseIterable {
        case terminationReturnsAfterExit = "terminateAppBundleAndWaitReturnsOnceExited"
        case terminateAppBundleAndWaitEscalatesToKill
        case terminationFailsIfKillIgnored = "terminateAppBundleAndWaitFailsWhenKillIgnored"
        case propagateEnumerationFailure = "terminateAppBundleAndWaitPropagatesEnumerationFailureWithoutEscalating"
    }

    @Test(arguments: AppTerminationCase.allCases)
    func appTermination(_ scenario: AppTerminationCase) throws {
        switch scenario {
        case .terminationReturnsAfterExit:
            try checkTerminationReturnsAfterExit()
        case .terminateAppBundleAndWaitEscalatesToKill:
            try checkTerminateAppBundleAndWaitEscalatesToKill()
        case .terminationFailsIfKillIgnored:
            try checkTerminationFailsIfKillIgnored()
        case .propagateEnumerationFailure:
            try checkPropagateEnumerationFailure()
        }
    }

    private func checkTerminationReturnsAfterExit() throws {
        // app_bundle_is_running: 0 = still running, 1 = exited.
        let result = try Self.runTerminationSnippet(
            appRunningStatuses: [0, 0, 1],
            command: """
                set +e
                terminate_app_bundle_and_wait /tmp/fake.app
                status=$?
                printf 'status=%s signals=%s\\n' "$status" "$TERMINATE_SIGNALS"
                exit "$status"
                """
        )

        #expect(result.exitStatus == 0)
        #expect(result.output.contains("status=0 signals=TERM"))
    }

    private func checkTerminateAppBundleAndWaitEscalatesToKill() throws {
        // Still running through the entire graceful wait (20 polls + 1 final
        // resample), then exits on the first poll after SIGKILL.
        let result = try Self.runTerminationSnippet(
            appRunningStatuses: Array(repeating: Int32(0), count: 21) + [1],
            command: """
                set +e
                terminate_app_bundle_and_wait /tmp/fake.app
                status=$?
                printf 'status=%s signals=%s\\n' "$status" "$TERMINATE_SIGNALS"
                exit "$status"
                """
        )

        #expect(result.exitStatus == 0)
        #expect(result.output.contains("status=0 signals=TERM,KILL"))
    }

    private func checkTerminationFailsIfKillIgnored() throws {
        // Still running through both the graceful wait (21 calls) and the
        // post-KILL wait (8 polls + 1 final resample = 9 calls).
        let result = try Self.runTerminationSnippet(
            appRunningStatuses: Array(repeating: Int32(0), count: 30),
            command: """
                set +e
                terminate_app_bundle_and_wait /tmp/fake.app
                status=$?
                printf 'status=%s signals=%s\\n' "$status" "$TERMINATE_SIGNALS"
                exit "$status"
                """
        )

        #expect(result.exitStatus == 3)
        #expect(result.output.contains("status=3 signals=TERM,KILL"))
    }

    private func checkPropagateEnumerationFailure() throws {
        let result = try Self.runTerminationSnippet(
            appRunningStatuses: [70],
            command: """
                set +e
                terminate_app_bundle_and_wait /tmp/fake.app
                status=$?
                printf 'status=%s signals=%s\\n' "$status" "$TERMINATE_SIGNALS"
                exit "$status"
                """
        )

        #expect(result.exitStatus == 70)
        // Only the initial TERM should fire — an enumeration failure is not
        // "the process ignored SIGTERM," so it must not escalate to KILL.
        #expect(result.output.contains("status=70 signals=TERM"))
    }

    static func selfTerminationGuardFunctions(from script: String) throws -> String {
        let start = try #require(script.range(of: "script_runs_inside_pid() {")?.lowerBound)
        let end = try #require(script.range(of: "\napp_bundle_is_running() {", range: start..<script.endIndex)?.lowerBound)
        return String(script[start..<end])
    }

    /// `app_bundle_pids` is stubbed to hand back either `$PPID` (this test
    /// process's real pid — a genuine ancestor of the spawned `bash -c`, not
    /// a synthetic one) or an unrelated pid, so the same real
    /// `terminate_app_bundle` body decides whether to refuse. `kill` is
    /// stubbed rather than actually invoked — this test only needs to know
    /// whether it was reached, not to signal anything.
    static func runSelfTerminationGuardSnippet(targetIsAncestor: Bool) throws -> ShellResult {
        let script = try buildAndRunScript()
        let functions = try selfTerminationGuardFunctions(from: script)
        let targetPID = targetIsAncestor ? "$PPID" : "999999"

        let bash = """
            set -euo pipefail
            PROCESS_ENUMERATION_FAILURE=70
            SELF_TERMINATION_REFUSED=71
            \(functions)

            app_bundle_pids() { echo \(targetPID); }
            kill() { KILL_CALLED=yes; return 0; }

            terminate_app_bundle /tmp/fake.app
            printf 'kill_called=%s\\n' "${KILL_CALLED:-no}"
            """

        return try runBash(bash)
    }

    /// `ps` is stubbed to fail outright, simulating the ancestry walk losing
    /// its ability to inspect a pid mid-walk (a reaped intermediate process,
    /// a transient `ps` failure). The target pid is unrelated to `$PPID` —
    /// the point is that the walk can never determine there ISN'T a match
    /// further up, so it must refuse rather than fall through to "safe."
    static func runSelfTerminationGuardAncestryFailureSnippet() throws -> ShellResult {
        let script = try buildAndRunScript()
        let functions = try selfTerminationGuardFunctions(from: script)

        let bash = """
            set -euo pipefail
            PROCESS_ENUMERATION_FAILURE=70
            SELF_TERMINATION_REFUSED=71
            \(functions)

            app_bundle_pids() { echo 999999; }
            ps() { return 1; }
            kill() { KILL_CALLED=yes; return 0; }

            terminate_app_bundle /tmp/fake.app
            printf 'kill_called=%s\\n' "${KILL_CALLED:-no}"
            """

        return try runBash(bash)
    }

    /// `app_bundle_in_state` through `terminate_app_bundle_and_wait`'s closing
    /// brace — everything `terminate_app_bundle_and_wait` needs, so it can run
    /// for real against a stubbed `app_bundle_is_running`/`terminate_app_bundle`
    /// instead of only being checked for literal text.
    private static func terminationHelperFunctions(from script: String) throws -> String {
        let start = try #require(script.range(of: "app_bundle_in_state() {")?.lowerBound)
        let functionStart = try #require(script.range(of: "\nterminate_app_bundle_and_wait() {", range: start..<script.endIndex))
        let closingBrace = try #require(script.range(of: "\n}", range: functionStart.upperBound..<script.endIndex))
        return String(script[start..<closingBrace.upperBound])
    }

    private static func runTerminationSnippet(appRunningStatuses: [Int32], command: String) throws -> ShellResult {
        let script = try buildAndRunScript()
        let functions = try terminationHelperFunctions(from: script)
        let statuses = appRunningStatuses.map(String.init).joined(separator: " ")
        let bash = """
            set -euo pipefail
            \(functions)

            APP_RUNNING_CALLS=0
            APP_RUNNING_STATUSES=(\(statuses))
            APP_RUNNING_DEFAULT_STATUS=0

            app_bundle_is_running() {
              APP_RUNNING_CALLS=$((APP_RUNNING_CALLS + 1))
              local index=$((APP_RUNNING_CALLS - 1))
              local status="${APP_RUNNING_STATUSES[$index]:-$APP_RUNNING_DEFAULT_STATUS}"
              return "$status"
            }

            TERMINATE_SIGNALS=""
            terminate_app_bundle() {
              local signal="${2:-TERM}"
              TERMINATE_SIGNALS="${TERMINATE_SIGNALS:+$TERMINATE_SIGNALS,}$signal"
            }

            sleep() { :; }

            \(command)
            """

        return try runBash(bash)
    }
}
