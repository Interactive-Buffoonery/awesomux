#if PANE_IO_E2E
    import AwesoMuxConfig
    import AwesoMuxCore
    import AwesoMuxLocalAPI
    import AwesoMuxLocalAPIAccess
    import AwesoMuxTestSupport
    import Foundation
    @testable import awesoMux

    extension LocalAPIE2E {
        @MainActor static func runDiscoveryScenarios(helper: String, artifact: URL) async throws {
            let profile = AppRuntimeProfile.development(
                worktreeID: UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
            )
            let support = try fixtureSupportDirectory(profile.environmentValue)
            let home = artifact.appending(path: "home").resolvingSymlinksInPath()
            guard support.resolvingSymlinksInPath().path.hasPrefix(home.path + "/"),
                let config = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"],
                URL(fileURLWithPath: config).resolvingSymlinksInPath().path == artifact.resolvingSymlinksInPath().path
            else { throw E2EFailure(message: "Run --discovery with isolated CFFIXED_USER_HOME and XDG_CONFIG_HOME") }

            let workspace = TerminalSession(title: "Discovery fixture", workingDirectory: artifact.path)
            let store = SessionStore(groups: [SessionGroup(name: "Discovery fixture", sessions: [workspace])])
            let runtime = GhosttyRuntime()
            let access = LocalAPIAccessStore(profile: profile.environmentValue, supportDirectoryURL: support)
            defer {
                access.relinquishAuthority()
                try? FileManager.default.removeItem(at: support)
            }
            let agent = try access.registerAgent(name: "Discovery fixture", scope: .workspace(workspace.id))
            let service = try LocalAPIService(
                store: store, runtime: runtime, accessStore: access,
                raiseWindow: {}, evictFloatingSlot: { _ in }, profile: profile
            )
            var endpoint: LocalAPIEndpoint?
            defer {
                service.stop()
                if let endpoint { try? FileManager.default.removeItem(atPath: endpoint.directoryPath) }
            }

            let arguments = ["--profile", profile.environmentValue, "--agent", agent.label, "get_capabilities"]
            let client = DiscoveryClient(helper: helper, arguments: arguments)
            try await client.checkHelp()
            try await client.checkConnectionFailure(client.run(arguments), error: "app_unavailable", guidance: "Allow outside apps")

            try access.setGloballyEnabled(true)
            endpoint = try LocalAPIEndpoint(profile: profile.environmentValue)
            try await client.checkGrants(access: access, agent: agent, workspace: workspace)
            try await client.checkRestrictedAccess(endpoint)
            guard client.failures.isEmpty else { throw E2EFailure(message: client.failures.joined(separator: "\n")) }
        }

        @MainActor private final class DiscoveryClient {
            let helper: String
            let arguments: [String]
            var failures: [String] = []

            init(helper: String, arguments: [String]) {
                self.helper = helper
                self.arguments = arguments
            }

            func run(_ arguments: [String], sandboxed: Bool = false) async throws -> (status: Int32, stdout: String) {
                try await LocalAPIE2E.runDiscoveryHelper(helper, arguments: arguments, sandboxed: sandboxed)
            }

            func check(_ condition: Bool, _ label: String, output: String) {
                if condition {
                    print("PASS: \(label)")
                } else {
                    failures.append(label)
                    print("FAIL: \(label)\n\(output)")
                }
            }

            func checkHelp() async throws {
                let help = try await run(["--help"])
                check(
                    help.status == 0 && help.stdout.contains("--profile <profile> --agent <name>")
                        && help.stdout.contains("get_capabilities") && help.stdout.contains("split --pane"),
                    "helper documents capabilities and pane syntax without credentials", output: help.stdout
                )
            }

            func checkConnectionFailure(_ result: (status: Int32, stdout: String), error: String, guidance: String) throws {
                let json = try JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
                check(
                    result.status == 1 && json?["error"] as? String == error
                        && (json?["message"] as? String)?.contains(guidance) == true,
                    "\(error) includes connection guidance", output: result.stdout
                )
            }

            func checkGrant(level: String, scope: String, workspaceID: UUID?, allowed: [String]) async throws {
                let result = try await run(arguments)
                let json = try JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
                let capabilities = json?["capabilities"] as? [String: Any]
                check(
                    result.status == 0 && capabilities?["accessLevel"] as? String == level
                        && capabilities?["workspaceScope"] as? String == scope
                        && (workspaceID == nil
                            ? capabilities?["workspaceID"] == nil : capabilities?["workspaceID"] as? String == workspaceID?.uuidString)
                        && (capabilities?["allowedOperations"] as? [String]).map(Set.init) == Set(allowed)
                        && capabilities?["operations"] as? [String] == LocalAPIOperation.allCases.map(\.rawValue),
                    "capabilities report current \(scope) \(level) grant", output: result.stdout
                )
            }

            func checkGrants(access: LocalAPIAccessStore, agent: LocalAPIConnectionGrant, workspace: TerminalSession) async throws {
                let observe = [
                    "get_connection_status", "get_capabilities", "list_agents", "get_agent_context", "get_attention_events", "list", "read",
                    "watch",
                ]
                let scopedControl = observe + ["split", "focus", "close", "paste", "key"]

                try await checkGrant(level: "observe", scope: "workspace", workspaceID: workspace.id, allowed: observe)
                try access.updateAgentGrant(connectionID: agent.id, level: .control, scope: .workspace(workspace.id))
                try await checkGrant(level: "control", scope: "workspace", workspaceID: workspace.id, allowed: scopedControl)
                try access.updateAgentGrant(connectionID: agent.id, level: .control, scope: .allWorkspaces)
                try await checkGrant(level: "control", scope: "all_workspaces", workspaceID: nil, allowed: scopedControl + ["create"])
            }

            func checkRestrictedAccess(_ endpoint: LocalAPIEndpoint?) async throws {
                try await checkConnectionFailure(
                    run(arguments, sandboxed: true), error: "socket_access_denied", guidance: "macOS denied"
                )
                guard let endpoint, chmod(endpoint.directoryPath, 0) == 0 else {
                    throw E2EFailure(message: "Could not restrict the fixture endpoint directory")
                }
                defer { chmod(endpoint.directoryPath, 0o700) }
                let restricted = try await run(arguments)
                let response = try JSONSerialization.jsonObject(with: Data(restricted.stdout.utf8)) as? [String: Any]
                check(
                    restricted.status == 1 && response?["error"] as? String == "insecure_endpoint",
                    "unreadable endpoint directory reports insecure_endpoint", output: restricted.stdout
                )
            }
        }

        private static func runDiscoveryHelper(
            _ helper: String, arguments: [String], sandboxed: Bool
        ) async throws -> (status: Int32, stdout: String) {
            try await Task.detached {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: sandboxed ? "/usr/bin/sandbox-exec" : helper)
                process.arguments =
                    sandboxed ? ["-p", "(version 1)(allow default)(deny network-outbound)", helper] + arguments : arguments
                defer { if process.isRunning { process.terminate() } }
                let output = try captureOutput(of: process, deadline: .seconds(10))
                if !output.stderr.isEmpty { print(output.stderr) }
                return (process.terminationStatus, output.stdout)
            }.value
        }
    }
#endif
