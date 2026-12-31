import AwesoMuxTestSupport
import Foundation
import Testing

@Suite("Build and run script")
struct BuildAndRunScriptTests {
    @Test("AMX staging rejects stale artifacts after failed builds")
    func amxStagingRequiresSuccessfulBuild() throws {
        let script = try Self.buildAndRunScript()
        let buildStart = try #require(script.range(of: "# Let Zig track SDK"))
        let buildEnd = try #require(
            script.range(of: "\nif [[ ! -f \"$GHOSTTY_SHARE/terminfo", range: buildStart.upperBound..<script.endIndex))
        let stageStart = try #require(script.range(of: "# Stage amx only"))
        let stageEnd = try #require(script.range(of: "\ncp -R \"$GHOSTTY_SHARE/", range: stageStart.upperBound..<script.endIndex))
        let temporaryDirectory = try TemporaryDirectory(prefix: "awesomux-amx-staging")
        defer { withExtendedLifetime(temporaryDirectory) {} }
        let root = temporaryDirectory.url
        try FileManager.default.createDirectory(at: root.appendingPathComponent("script"), withIntermediateDirectories: true)
        let builder = root.appendingPathComponent("script/build_amx.sh")
        try Data("#!/bin/bash\nexit \"$BUILD_STATUS\"\n".utf8).write(to: builder)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: builder.path)
        let artifact = root.appendingPathComponent("amx")
        try Data("old-artifact".utf8).write(to: artifact)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: artifact.path)

        for (buildStatus, required) in [(1, false), (1, true), (0, false), (0, true)] {
            let staged = root.appendingPathComponent("staged-\(buildStatus)-\(required)")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [
                "-c",
                """
                set -euo pipefail
                mode_requires_amx() { \(required ? "true" : "false"); }
                amx_install_error() { echo "$*" >&2; }
                \(script[buildStart.lowerBound..<buildEnd.lowerBound])
                \(script[stageStart.lowerBound..<stageEnd.lowerBound])
                """,
            ]
            var environment = ProcessInfo.processInfo.environment
            environment["ROOT_DIR"] = root.path
            environment["AMX_BUILT_BINARY"] = artifact.path
            environment["AMX_BINARY"] = staged.path
            environment["BUILD_STATUS"] = String(buildStatus)
            process.environment = environment
            let captured = try captureOutput(of: process)
            #expect(process.terminationStatus == (buildStatus != 0 && required ? 1 : 0), "\(captured.stderr)")
            #expect(FileManager.default.fileExists(atPath: staged.path) == (buildStatus == 0))
            #expect(FileManager.default.isExecutableFile(atPath: artifact.path))
            if buildStatus != 0 {
                #expect(captured.stderr.contains("amx build failed"))
            }
        }
    }

    @Test("candidate pid enumeration finds a name-matching ancestor process")
    func candidatePIDEnumerationFindsAncestorProcess() throws {
        // `pgrep -x` silently excludes the pgrep process's own ancestors, so a
        // running awesoMux instance hosting the very pane this script runs in
        // never showed up as a candidate (awesomux#281). Reproduce that exact
        // shape for real: a helper process that forks a child bash (instead of
        // exec'ing over itself) stays alive under a controlled name while its
        // child calls the function under test, making the helper a genuine
        // process-tree ancestor of that call — not just a same-name process.
        let result = try Self.runCandidatePIDAncestorSnippet()

        #expect(result.exitStatus == 0, "stderr: \(result.error)")
        #expect(result.output.contains("ancestor_found=yes"), "stdout: \(result.output)")
    }

    @Test("candidate pid enumeration fails closed when ps itself fails")
    func candidatePIDEnumerationFailsClosedOnPSFailure() throws {
        // The rewrite moved the ps-failure handling inline; nothing else in
        // this suite drives `ps` itself failing (the other enumeration-failure
        // tests stub `app_bundle_pids`/`app_bundle_is_running` a layer up), so
        // this is the only test that would catch a regression in that branch.
        let result = try Self.runCandidatePIDsPSFailureSnippet()

        #expect(result.exitStatus == 70, "stderr: \(result.error)")
        #expect(result.error.contains("unable to enumerate running awesoMux processes (ps exited"))
    }

    enum AncestryProtectionCase: String, CaseIterable {
        case terminateAppBundleRefusesSelfTermination
        case terminateAppBundleKillsNonAncestorTarget
        case refuseTerminationIfAncestryUnknown = "terminateAppBundleRefusesWhenAncestryInspectionFails"
    }

    @Test(arguments: AncestryProtectionCase.allCases)
    func ancestryProtection(_ scenario: AncestryProtectionCase) throws {
        switch scenario {
        case .terminateAppBundleRefusesSelfTermination:
            // Fixing the ancestor-detection bug above means an ancestor awesoMux
            // instance now correctly shows up as a termination candidate — but a
            // non-command-bridged pane (the default; ADR-0011) has awesoMux
            // itself holding the pane's PTY, so terminating an ancestor SIGHUPs
            // this very script before it can relaunch anything. `$PPID` inside
            // the spawned `bash -c` is genuinely this test process's pid, so
            // `app_bundle_pids` returning it is a real ancestor relationship, not
            // a stubbed one.
            let result = try Self.runSelfTerminationGuardSnippet(targetIsAncestor: true)

            #expect(result.exitStatus == 71, "stderr: \(result.error)")
            #expect(result.error.contains("refusing to terminate"))
            // Absence is meaningful here despite `captureOutput` being able to
            // return truncated output: the child is a single `bash -c` that
            // backgrounds nothing, so no grandchild can still be writing when it
            // exits, and the sibling test below drives this same helper with
            // `targetIsAncestor: false` and asserts this exact marker IS present —
            // proving the marker reaches the capture when the guard does not fire.
            #expect(!result.output.contains("kill_called=yes"))
        case .terminateAppBundleKillsNonAncestorTarget:
            let result = try Self.runSelfTerminationGuardSnippet(targetIsAncestor: false)

            #expect(result.exitStatus == 0, "stderr: \(result.error)")
            #expect(result.output.contains("kill_called=yes"), "stdout: \(result.output)")
        case .refuseTerminationIfAncestryUnknown:
            // A guard whose entire job is refusing an unsafe kill must not fail
            // open: if `ps` can't be consulted mid-walk, that must not silently
            // resolve to "not an ancestor, safe to kill" (found by code review —
            // the walk originally treated a failed/empty ppid lookup exactly
            // like reaching pid 1 with no match).
            let result = try Self.runSelfTerminationGuardAncestryFailureSnippet()

            #expect(result.exitStatus == 70, "stderr: \(result.error)")
            // Same reasoning as the self-termination test above: one `bash -c`
            // child, nothing backgrounded, and `terminateAppBundleKillsNonAncestorTarget`
            // proves this marker survives the capture when `kill` is actually reached.
            #expect(!result.output.contains("kill_called=yes"), "stdout: \(result.output)")
        }
    }

    static func buildAndRunScript() throws -> String {
        let url = try packageRootURL().appendingPathComponent("script/build_and_run.sh")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private static func candidatePIDsFunction(from script: String) throws -> String {
        let start = try #require(script.range(of: "awesomux_candidate_pids() {")?.lowerBound)
        let end = try #require(script.range(of: "\n\n# PIDs whose actual executable", range: start..<script.endIndex)?.lowerBound)
        return String(script[start..<end])
    }

    /// Compiles a tiny helper that forks a child instead of exec'ing over
    /// itself, then waits for it — so the helper process survives under its
    /// own compiled-name `comm` while its child (and that child's own `bash
    /// -c` grandchild, which calls `awesomux_candidate_pids`) runs beneath
    /// it. That makes the helper a real process-tree ancestor of the
    /// enumeration call, the exact shape pgrep -x silently excludes.
    private static func runCandidatePIDAncestorSnippet() throws -> ShellResult {
        let script = try buildAndRunScript()
        let function = try candidatePIDsFunction(from: script)

        let tempDir = try TemporaryDirectory()
        // `tempDir` has no further direct reference after deriving these two
        // URLs, so ARC is free to run its deinit (which deletes the
        // directory) before the compile/exec steps below finish with it —
        // the same bug already fixed at its other call sites in
        // GhosttyConfigEnvironmentTests.swift and HelperConnectionTests.swift.
        defer { withExtendedLifetime(tempDir) {} }
        let helperName = "amxpidtest"
        let sourceURL = tempDir.url.appendingPathComponent("\(helperName).c")
        let helperURL = tempDir.url.appendingPathComponent(helperName)

        try compileAncestorHelper(sourceURL: sourceURL, helperURL: helperURL)

        let bash = """
            set -euo pipefail
            parent_pid="$PPID"
            APP_NAME=\(helperName)
            PROCESS_ENUMERATION_FAILURE=70
            \(function)

            candidates="$(awesomux_candidate_pids)"
            ancestor_found=no
            for pid in $candidates; do
              [[ "$pid" == "$parent_pid" ]] && ancestor_found=yes
            done
            printf 'parent_pid=%s ancestor_found=%s candidates=[%s]\\n' "$parent_pid" "$ancestor_found" "$candidates"
            """

        let process = Process()
        process.executableURL = helperURL
        process.arguments = ["/bin/bash", "-c", bash]
        let captured = try captureOutput(of: process)

        return ShellResult(
            exitStatus: process.terminationStatus,
            output: captured.stdout,
            error: captured.stderr
        )
    }

    private static func compileAncestorHelper(sourceURL: URL, helperURL: URL) throws {
        let source = """
            #include <unistd.h>
            #include <sys/wait.h>
            int main(int argc, char **argv) {
                pid_t pid = fork();
                if (pid == 0) {
                    execvp(argv[1], &argv[1]);
                    _exit(127);
                }
                int status = 0;
                waitpid(pid, &status, 0);
                return WEXITSTATUS(status);
            }
            """
        try source.write(to: sourceURL, atomically: true, encoding: .utf8)

        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        compile.arguments = ["-O0", "-o", helperURL.path, sourceURL.path]
        try compile.run()
        try compile.waitUntilExitEventually()
        try #require(compile.terminationStatus == 0, "clang failed to compile the ancestor-process test helper")
    }

    private static func runCandidatePIDsPSFailureSnippet() throws -> ShellResult {
        let script = try buildAndRunScript()
        let function = try candidatePIDsFunction(from: script)

        let bash = """
            set -euo pipefail
            APP_NAME=awesoMux
            PROCESS_ENUMERATION_FAILURE=70
            \(function)

            ps() { echo "ps: permission denied" >&2; return 1; }
            awesomux_candidate_pids
            """

        return try runBash(bash)
    }

    static func runBash(_ bash: String) throws -> ShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", bash]
        let captured = try captureOutput(of: process)
        return ShellResult(
            exitStatus: process.terminationStatus,
            output: captured.stdout,
            error: captured.stderr
        )
    }

    struct ShellResult {
        let exitStatus: Int32
        let output: String
        let error: String
    }

    // Stop before the later --perf-install call, which could mask a missing call in install_app.
}
