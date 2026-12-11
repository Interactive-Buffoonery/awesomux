#if DEBUG
    import AppKit
    import AwesoMuxBridgeProtocol
    import AwesoMuxCore
    import AwesoMuxLocalAPI
    import AwesoMuxLocalAPIAccess
    @testable import awesoMux

    extension LocalAPIE2E {
        @MainActor static func runPaneIOScenarios(helper: String, artifact: URL) async throws -> [String] {
            var checks: [String] = []
            func check(_ condition: Bool, _ name: String) throws {
                guard condition else { throw E2EFailure(message: name) }
                checks.append(name)
                print("PASS: \(name)")
            }

            let configDirectory = artifact.appendingPathComponent("ghostty", isDirectory: true)
            try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
            try """
            command = /bin/sh
            shell-integration = none
            keybind = escape=ignore
            """.write(
                to: configDirectory.appendingPathComponent("config.ghostty"), atomically: true, encoding: .utf8
            )
            let previousConfigHome = getenv("XDG_CONFIG_HOME").map { String(cString: $0) }
            setenv("XDG_CONFIG_HOME", artifact.path, 1)
            defer {
                if let previousConfigHome { setenv("XDG_CONFIG_HOME", previousConfigHome, 1) } else { unsetenv("XDG_CONFIG_HOME") }
            }

            let app = NSApplication.shared
            let runtime = GhosttyRuntime()
            guard runtime.isReady else { throw E2EFailure(message: "Ghostty runtime did not initialize") }
            defer { runtime.discardAllSurfaces() }
            let profile = "development:" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
            let front = TerminalSession(title: "Front", workingDirectory: artifact.path)
            let pane = TerminalPane(
                title: "Worker", isTitleUserEdited: true, workingDirectory: artifact.path, executionPlan: .local
            )
            let back = TerminalSession(title: "Back", workingDirectory: artifact.path, layout: .pane(pane))
            let store = SessionStore(groups: [SessionGroup(name: "Pane I/O E2E", sessions: [front, back])])
            store.selectedSessionID = front.id
            let keyWindow = app.keyWindow
            let firstResponder = keyWindow?.firstResponder

            let supportDirectory = try fixtureSupportDirectory(profile)
            defer { try? FileManager.default.removeItem(at: supportDirectory) }
            let access = LocalAPIAccessStore(profile: profile, supportDirectoryURL: supportDirectory)
            defer { access.relinquishAuthority() }
            let observer = try access.registerAgent(name: "Pane observer", scope: .workspace(back.id))
            let controller = try access.registerAgent(name: "Pane controller", level: .control, scope: .workspace(back.id))
            try access.setGloballyEnabled(true)
            let authorization = access.runtimeAuthority.provider
            let server = try LocalAPIServer(profile: profile, authorization: authorization) { request, instance, lease in
                store.bindLocalAPIInstance(instance)
                guard let operation = LocalAPIOperation(rawValue: request.operation), operation.isPaneIO else {
                    return LocalAPIResponse(requestID: request.requestID, error: .unsupportedOperation)
                }
                let mutation = request.targetVersion.map { _ in
                    Task { @MainActor in
                        // Run after native extraction has started, before it returns to the capture.
                        runtime.scrollbackReadCoordinator.deferReload {
                            store.applyDetectedAgentState(
                                id: back.id, paneID: pane.id, detectedState: nil, agentKind: .codex, clearsAttention: false
                            )
                        }
                    }
                }
                let response = await LocalAPIService.paneIOResponse(
                    request, operation: operation, instance: instance, lease: lease,
                    authorization: authorization, store: store, runtime: runtime
                )
                if let mutation, await !mutation.value {
                    return LocalAPIResponse(requestID: request.requestID, error: .transportFailure)
                }
                return response
            }
            server.start()
            defer { server.stop() }

            func call(
                _ operation: LocalAPIOperation, _ options: [String] = [], as grant: LocalAPIConnectionGrant? = nil
            ) async throws -> LocalAPIResponse {
                try await callHelper(
                    helper: helper, profile: profile, name: (grant ?? controller).label, operation: operation,
                    extra: ["--name", pane.title] + options
                )
            }

            let unavailable = try await call(.read, as: observer)
            try check(
                unavailable.error == .unavailable && runtime.cachedSurfaceView(for: pane.id) == nil,
                "Observe read leaves a surface-less pane unavailable"
            )
            let headless = try await call(.read)
            try check(
                headless.error == nil && headless.pane?.paneID == pane.id
                    && runtime.cachedSurfaceView(for: pane.id)?.surface != nil
                    && runtime.cachedSurfaceView(for: pane.id)?.window == nil
                    && store.selectedSessionID == front.id && store.session(id: front.id)?.activePaneID == front.activePaneID
                    && app.keyWindow === keyWindow && keyWindow?.firstResponder === firstResponder,
                "Control creates a headless surface without changing focus or the key window"
            )

            let deniedPaste = try await call(.paste, ["--text", "blocked"], as: observer)
            try check(deniedPaste.error == .permissionDenied, "Observe cannot paste")
            let deniedKey = try await call(.key, ["--key", "enter"], as: observer)
            try check(deniedKey.error == .permissionDenied, "Observe cannot send a key")

            let bound = try await call(.key, ["--key", "escape"])
            try check(bound.error == .permissionDenied, "a configured Ghostty binding is refused")
            let unknown = try await call(.key, ["--key", "cmd-q"])
            try check(unknown.error == .invalidRequest, "a key outside the allowlist is refused")

            let paste = try await call(.paste, ["--text", "printf 'PANE_%s\\n' IO > .pane-io && cat .pane-io"])
            let enter = try await call(.key, ["--key", "enter"])
            let marker = artifact.appendingPathComponent(".pane-io")
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            var observed: LocalAPIResponse?
            repeat {
                observed = try await call(.read, as: observer)
                if observed?.text?.contains("PANE_IO") == true { break }
                try await Task.sleep(for: .milliseconds(25))
            } while ContinuousClock.now < deadline
            try check(
                paste.pane == headless.pane && enter.pane == headless.pane
                    && (try? String(contentsOf: marker, encoding: .utf8)) == "PANE_IO\n",
                "Control paste and Enter reach the local shell through its surface"
            )
            try check(
                observed?.pane == headless.pane && observed?.text?.contains("PANE_IO") == true,
                "Observe reads terminal output and target identity"
            )
            guard let target = headless.pane else { throw E2EFailure(message: "headless read omitted the target") }
            let stale = try await callHelper(
                helper: helper, profile: profile, name: observer.label, operation: .read,
                extra: ["--pane", target.paneID.uuidString, "--target-version", target.targetVersion.uuidString]
            )
            try check(
                stale.error == .staleTarget && stale.text == nil && runtime.cachedSurfaceView(for: pane.id)?.surface != nil,
                "a target version changed during the native read returns stale_target"
            )
            return checks
        }
    }
#endif
