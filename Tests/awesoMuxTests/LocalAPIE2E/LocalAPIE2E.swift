import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPI
import AwesoMuxLocalAPIAccess
import AwesoMuxTestSupport
import Darwin
import Foundation
#if PANE_IO_E2E
    @testable import awesoMux
#endif

struct E2EFailure: Error { let message: String }

@main
struct LocalAPIE2E {
    @MainActor static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.count == 2, args[0] == "--command-attention-only" {
            let artifact = URL(fileURLWithPath: args[1], isDirectory: true)
            try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: true)
            _ = try await runCommandAttentionScenarios(artifact: artifact)
            return
        }
        if args.count == 2, args[0] == "--crash-host" {
            let host = try LocalAPIServer(profile: args[1]) { _, _, _ in LocalAPIResponse() }
            host.start()
            defer { host.stop() }
            FileHandle.standardOutput.write(Data("READY\n".utf8))
            try await Task.sleep(for: .seconds(60))
            return
        }
        if args.count == 2, args[0] == "--seed-native" {
            let directory = args[1]
            let sessions = ["API E2E Codex", "API E2E Claude"].map {
                TerminalSession(title: $0, workingDirectory: directory)
            }
            let seed = SessionStore(groups: [SessionGroup(name: "Local API E2E", sessions: sessions)])
            FileHandle.standardOutput.write(try JSONEncoder().encode(seed.snapshot()))
            return
        }
        if args.count == 3, args[0] == "--discovery" {
            await runDiscoveryMode(args)
            return
        }
        if args.count == 3, args[0] == "--watch" {
            await runWatchMode(args)
            return
        }
        if args.count == 3, args[0] == "--pane-io" {
            await runPaneIOMode(args)
            return
        }
        guard args.count == 2 else { throw E2EFailure(message: "Expected helper path and artifact directory") }
        let helper = args[0]
        let artifact = URL(fileURLWithPath: args[1], isDirectory: true)
        try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: true)
        try await runContractChecks(helper: helper, artifact: artifact)
    }

    @MainActor private static func runDiscoveryMode(_ args: [String]) async {
        #if PANE_IO_E2E
            let artifact = URL(fileURLWithPath: args[2], isDirectory: true).standardizedFileURL
            do {
                try await runDiscoveryScenarios(helper: args[1], artifact: artifact)
                return
            } catch {
                let message = (error as? E2EFailure)?.message ?? String(describing: error)
                FileHandle.standardError.write(Data("Discovery failed. \(message)\n".utf8))
                exit(EX_SOFTWARE)
            }
        #else
            FileHandle.standardError.write(
                Data("Rebuild local-api-e2e in Debug with AWESOMUX_PANE_IO_E2E=1 to run --discovery.\n".utf8))
            exit(EX_UNAVAILABLE)
        #endif
    }

    @MainActor private static func runWatchMode(_ args: [String]) async {
        #if PANE_IO_E2E
            let artifact = URL(fileURLWithPath: args[2], isDirectory: true).standardizedFileURL
            do {
                try await SessionPersistence.withTemporarySupportDirectoryAsync(artifact.appendingPathComponent("support")) {
                    try await runWatchScenarios(helper: args[1], artifact: artifact)
                }
                return
            } catch {
                let message = (error as? E2EFailure)?.message ?? String(describing: error)
                FileHandle.standardError.write(Data("Watch failed. \(message)\n".utf8))
                exit(EX_SOFTWARE)
            }
        #else
            FileHandle.standardError.write(Data("Rebuild local-api-e2e in Debug with AWESOMUX_PANE_IO_E2E=1 to run --watch.\n".utf8))
            exit(EX_UNAVAILABLE)
        #endif
    }

    @MainActor private static func runPaneIOMode(_ args: [String]) async {
        #if PANE_IO_E2E
            guard #available(macOS 26.0, *) else {
                FileHandle.standardError.write(Data("Pane I/O scenarios require macOS 26 or newer.\n".utf8))
                exit(EX_UNAVAILABLE)
            }
            let artifact = URL(fileURLWithPath: args[2], isDirectory: true).standardizedFileURL
            do {
                let checks = try await SessionPersistence.withTemporarySupportDirectoryAsync(artifact.appendingPathComponent("support")) {
                    try await runPaneIOScenarios(helper: args[1], artifact: artifact)
                }
                try JSONEncoder().encode(checks).write(to: artifact.appendingPathComponent("pane-io.json"))
                print("Passed \(checks.count) native pane I/O checks.")
                return
            } catch {
                let message = (error as? E2EFailure)?.message ?? String(describing: error)
                FileHandle.standardError.write(Data("Pane I/O failed. \(message)\n".utf8))
                exit(EX_SOFTWARE)
            }
        #else
            FileHandle.standardError.write(Data("Rebuild local-api-e2e in Debug with AWESOMUX_PANE_IO_E2E=1 to run --pane-io.\n".utf8))
            exit(EX_UNAVAILABLE)
        #endif
    }

    @MainActor private static func runContractChecks(helper: String, artifact: URL) async throws {
        print("Running local API contract and transport checks. Use --pane-io for native pane I/O.")
        var checks = try await runLayoutScenarios(helper: helper)
        let profile = "development:" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let first = TerminalPane(title: "Codex", workingDirectory: "/tmp", agentKind: .codex, executionPlan: .local)
        let second = TerminalPane(title: "Claude", workingDirectory: "/tmp", agentKind: .claudeCode, executionPlan: .local)
        let workspace = TerminalSession(
            title: "API E2E", workingDirectory: "/tmp",
            layout: .split(
                TerminalSplit(
                    orientation: .horizontal, first: .pane(first), second: .pane(second)
                )))
        let store = SessionStore(groups: [SessionGroup(name: "E2E", sessions: [workspace])])
        let supportDirectory = try fixtureSupportDirectory(profile)
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let access = LocalAPIAccessStore(profile: profile, supportDirectoryURL: supportDirectory)
        let fixture = try access.registerAgent(name: "Roster fixture", scope: .workspace(workspace.id))
        func check(_ condition: Bool, _ name: String) throws {
            guard condition else { throw E2EFailure(message: name) }
            checks.append(name)
            print("PASS: \(name)")
        }
        let state = RosterState(store)
        let scenario = RosterJourney(
            helper: helper, profile: profile, artifact: artifact, first: first, second: second, workspace: workspace, state: state,
            fixture: fixture, check: check)
        let server = try scenario.startServer()
        defer { server.stop() }
        let (initial, original) = try await scenario.checkRoster()
        try await scenario.checkTransport()
        try await scenario.checkAuthorization()
        try await scenario.checkOverflow(initial)
        try await scenario.checkRestart(server, initial: initial, original: original)
        try await scenario.checkSocketRecovery()
        checks.append(contentsOf: try await runGrantScenarios(helper: helper, artifact: artifact, agents: state.store.localAPIAgents()))
        checks.append(contentsOf: try await runContextScenarios(helper: helper, artifact: artifact))
        checks.append(contentsOf: try await runAttentionScenarios(helper: helper, artifact: artifact))
        checks.append(contentsOf: try await runCommandAttentionScenarios(artifact: artifact.appending(path: "commands")))
        let report: [String: Any] = [
            "kind": "socket/store/helper, connection grants, and exact-context fixture E2E", "profile": profile, "checks": checks,
            "realAgentNativeProof": "separate artifact required",
        ]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(
            to: artifact.appendingPathComponent("report.json"))
    }

    static func throwawayResponse() -> LocalAPIResponse { LocalAPIResponse(error: .transportFailure) }

    static func fixtureSupportDirectory(_ profile: String) throws -> URL {
        guard let directory = AppRuntimeProfile(localAPIProfile: profile)?.supportDirectoryURL,
            !FileManager.default.fileExists(atPath: directory.path)
        else { throw E2EFailure(message: "Expected a fresh helper profile") }
        return directory
    }

    static func callHelper(
        helper: String,
        profile: String,
        name: String,
        operation: LocalAPIOperation = .listAgents,
        extra: [String] = []
    ) async throws -> LocalAPIResponse {
        try await Task.detached {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: helper)
            process.arguments = ["--profile", profile, "--agent", name, operation.rawValue] + extra
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            try process.waitUntilExitEventually()
            return try LocalAPIContract.decoder().decode(LocalAPIResponse.self, from: data)
        }.value
    }
}
