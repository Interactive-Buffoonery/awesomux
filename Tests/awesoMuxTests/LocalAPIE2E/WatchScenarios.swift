#if PANE_IO_E2E
    import AppKit
    import AwesoMuxConfig
    import AwesoMuxCore
    import AwesoMuxLocalAPI
    import AwesoMuxLocalAPIAccess
    import AwesoMuxTestSupport
    import Darwin
    @testable import awesoMux

    extension LocalAPIE2E {
        @MainActor static func runWatchScenarios(helper: String, artifact: URL) async throws {
            let profile = AppRuntimeProfile.current
            let home = try prepareWatchEnvironment(profile: profile, artifact: artifact)
            _ = NSApplication.shared
            let runtime = GhosttyRuntime()
            guard runtime.isReady else { throw E2EFailure(message: "Ghostty runtime did not initialize") }
            let workspace = try makeWatchWorkspace(artifact: artifact)
            let access = LocalAPIAccessStore(
                profile: profile.environmentValue, supportDirectoryURL: try fixtureSupportDirectory(profile.environmentValue)
            )
            defer { access.relinquishAuthority() }
            let observer = try access.registerAgent(name: "Observer", scope: .workspace(workspace.back.id))
            let controller = try access.registerAgent(name: "Controller", level: .control, scope: .workspace(workspace.back.id))
            let service = try LocalAPIService(
                store: workspace.store, runtime: runtime, accessStore: access,
                raiseWindow: { assertionFailure("watch raised the window") }, evictFloatingSlot: { _ in },
                profile: profile
            )
            defer { service.stop() }

            let amx = watchRunner(home: home, daemonDirectory: profile.amxSocketDirectoryPath)
            let name = ["--name", "Worker"]
            let id = ["--pane", workspace.pane.id.uuidString]
            var children: [Process] = []
            func cleanup() async {
                for child in children where child.isRunning { child.terminate() }
                for child in children where child.isRunning { try? await child.waitUntilExitEventually(deadline: .seconds(2)) }
                runtime.discardAllSurfaces()
                for owned in [workspace.pane, workspace.frontPane, workspace.legacy, workspace.reloadPane] {
                    _ = await AmxBackend.killSession(owned.terminalSessionID)
                }
            }

            func track(_ child: Process) { children.append(child) }
            let scenario = WatchJourney(
                helper: helper, artifact: artifact, home: home, profile: profile, frontPane: workspace.frontPane, pane: workspace.pane,
                remote: workspace.remote,
                legacy: workspace.legacy, reloadPane: workspace.reloadPane, front: workspace.front, back: workspace.back,
                legacyWorkspace: workspace.legacyWorkspace, store: workspace.store,
                runtime: runtime, access: access, observer: observer, controller: controller, amx: amx, name: name, id: id, track: track)
            do {
                try await scenario.checkDaemonAccess()
                try await scenario.checkWatchAdmission()
                let target = try await scenario.bootstrapWatch()
                let (streams, replacement) = try await scenario.checkWatchCapacity(target)
                try await scenario.checkScopeChanges(target, streams: streams, replacement: replacement)
                try await scenario.checkWatchTeardown()
                await cleanup()
            } catch {
                await cleanup()
                throw error
            }
        }

        @MainActor private struct WatchWorkspace {
            let frontPane: TerminalPane
            let pane: TerminalPane
            let remote: TerminalPane
            let legacy: TerminalPane
            let reloadPane: TerminalPane
            let front: TerminalSession
            let back: TerminalSession
            let legacyWorkspace: TerminalSession
            let store: SessionStore
        }

        @MainActor private static func makeWatchWorkspace(artifact: URL) throws -> WatchWorkspace {
            let front = TerminalSession(title: "Front", workingDirectory: artifact.path)
            let pane = TerminalPane(
                title: "Worker", isTitleUserEdited: true, workingDirectory: artifact.path, agentKind: .codex, executionPlan: .local
            )
            let remote = TerminalPane(
                title: "Remote", isTitleUserEdited: true, workingDirectory: artifact.path,
                executionPlan: .ssh(SSHExecution(target: RemoteTarget(parsing: "watch.invalid")!))
            )
            let reloadPane = TerminalPane(title: "Reload", workingDirectory: artifact.path, executionPlan: .local)
            let back = TerminalSession(
                title: "Back", workingDirectory: artifact.path,
                layout: .split(
                    TerminalSplit(
                        orientation: .horizontal, first: .pane(pane),
                        second: .split(TerminalSplit(orientation: .vertical, first: .pane(remote), second: .pane(reloadPane)))
                    ))
            )
            let legacy = TerminalPane(title: "Retained", isTitleUserEdited: true, workingDirectory: artifact.path, executionPlan: .local)
            let legacyWorkspace = TerminalSession(title: "Retained", workingDirectory: artifact.path, layout: .pane(legacy))
            let store = SessionStore(groups: [SessionGroup(name: "Watch E2E", sessions: [front, back, legacyWorkspace])])
            store.selectedSessionID = front.id
            guard let frontPane = front.layout.pane(id: front.activePaneID) else {
                throw E2EFailure(message: "Missing the foreground fixture pane")
            }
            return WatchWorkspace(
                frontPane: frontPane, pane: pane, remote: remote, legacy: legacy, reloadPane: reloadPane,
                front: front, back: back, legacyWorkspace: legacyWorkspace, store: store)
        }

        @MainActor private static func watchRunner(home: URL, daemonDirectory: String) -> BoundedCommandRunner {
            BoundedCommandRunner(
                executableCandidates: [AmxBackend.bundledExecutableURL()!.path], timeout: .seconds(3),
                environment: [
                    "ZMX_DIR": daemonDirectory, "ZMX_DIR_MODE": "700", "HOME": home.path,
                    "CFFIXED_USER_HOME": home.path, "SHELL": "/bin/sh",
                ]
            )
        }

        @MainActor private static func prepareWatchEnvironment(profile: AppRuntimeProfile, artifact: URL) throws -> URL {
            let home = artifact.appendingPathComponent("home").resolvingSymlinksInPath()
            let environment = ProcessInfo.processInfo.environment
            let support = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
            )
            guard case .development(.some) = profile, Bundle.main.bundleURL.resolvingSymlinksInPath().path.hasPrefix(artifact.path + "/"),
                support.resolvingSymlinksInPath().path.hasPrefix(home.path + "/"),
                environment["HOME"] == home.path, environment["XDG_CONFIG_HOME"] == artifact.path,
                environment["SHELL"] == "/bin/sh", AmxBackend.bundledExecutableURL() != nil
            else {
                throw E2EFailure(
                    message: """
                        Run script/local-api-e2e/watch.sh for an isolated home, daemon directory and pinned amx
                        Bundle: \(Bundle.main.bundleURL.path); profile: \(profile.environmentValue)
                        Support: \(support.path); expected home: \(home.path); HOME: \(environment["HOME"] ?? "missing")
                        Config: \(environment["XDG_CONFIG_HOME"] ?? "missing"); artifact: \(artifact.path)
                        Shell: \(environment["SHELL"] ?? "missing"); bundled amx: \(AmxBackend.bundledExecutableURL()?.path ?? "missing")
                        """)
            }
            let daemonDirectory = profile.amxSocketDirectoryPath
            guard mkdir(daemonDirectory, 0o700) == 0 else {
                throw E2EFailure(message: "Could not reserve fresh daemon directory \(daemonDirectory)")
            }
            do {
                try daemonDirectory.write(to: artifact.appendingPathComponent("daemon-directory"), atomically: true, encoding: .utf8)
            } catch {
                _ = rmdir(daemonDirectory)
                throw error
            }

            let config = artifact.appendingPathComponent("ghostty")
            try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
            try "command = /usr/bin/env \"HOME=\(home.path)\" ENV=/dev/null /bin/sh\nshell-integration = none\n".write(
                to: config.appendingPathComponent("config.ghostty"), atomically: true, encoding: .utf8
            )
            return home
        }

        @MainActor fileprivate static func drainCleanExitBeforeWatchWrites(
            release: URL, channel: AmxStatusChannel, watcher: AmxStatusFileWatcher
        ) throws {
            // Hold this main-actor turn until the real attach reports the exit,
            // so supervision starts before the watch can commit its last output.
            try Data().write(to: release)
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            repeat {
                if let status = try? String(contentsOf: channel.fileURL, encoding: .utf8),
                    AmxStatusEvent.parseLines(status, expectedToken: channel.token).contains(where: {
                        $0.kind == .sessionEnd(reason: .shellExit, code: 0)
                    })
                {
                    watcher.drainPendingEvents()
                    return
                }
                usleep(5_000)
            } while ContinuousClock.now < deadline
            throw E2EFailure(message: "The zmx attach did not report the clean shell exit")
        }

        @MainActor fileprivate struct WatchJourney {
            let helper: String
            let artifact: URL
            let home: URL
            let profile: AppRuntimeProfile
            let frontPane: TerminalPane
            let pane: TerminalPane
            let remote: TerminalPane
            let legacy: TerminalPane
            let reloadPane: TerminalPane
            let front: TerminalSession
            let back: TerminalSession
            let legacyWorkspace: TerminalSession
            let store: SessionStore
            let runtime: GhosttyRuntime
            let access: LocalAPIAccessStore
            let observer: LocalAPIConnectionGrant
            let controller: LocalAPIConnectionGrant
            let amx: BoundedCommandRunner
            let name: [String]
            let id: [String]
            let track: @MainActor (Process) -> Void

            func check(_ condition: Bool, _ label: String) throws {
                guard condition else { throw E2EFailure(message: label) }
                print("PASS: \(label)")
            }

            func call(_ operation: LocalAPIOperation, _ args: [String]) async throws -> LocalAPIResponse {
                try await LocalAPIE2E.callHelper(
                    helper: helper, profile: profile.environmentValue, name: controller.label, operation: operation, extra: args
                )
            }

            func watch(_ label: String, grant: String, _ args: [String]) throws -> WatchChild {
                let child = try WatchChild(
                    helper: helper, profile: profile.environmentValue, grant: grant, args: args, artifact: artifact, label: label
                )
                track(child.process)
                return child
            }

            func send(_ command: String, to paneID: UUID? = nil) async throws {
                let args = paneID.map { ["--pane", $0.uuidString] } ?? id
                let paste = try await call(.paste, args + ["--text", command])
                let enter = try await call(.key, args + ["--key", "enter"])
                guard paste.error == nil, enter.error == nil else {
                    throw E2EFailure(message: "Control could not send the watch probe via the surface")
                }
            }

            func checkDaemonAccess() async throws {
                runtime.configureCommandBridgeEnabledProvider { true }
                let recovery = AmxBackend.bridgeAttachCommand(
                    for: remote.terminalSessionID, status: nil, remote: remote.executionPlan.remoteTarget!,
                    stateFilePath: home.appendingPathComponent("state").path, helperPath: "/bin/sh", existingOnly: true
                )
                try check(
                    recovery?.contains("attach --existing ") == true && recovery?.contains("--managed-watch-key-file") == false,
                    "SSH recovery only attaches to a running carrier"
                )
                let original = try await mount(frontPane, workspace: front)
                for command in [["history"], ["watch"], ["send"]] {
                    let arguments = command + [frontPane.terminalSessionID.rawValue] + (command == ["send"] ? ["forbidden"] : [])
                    let result = await amx.runDetailed(arguments: arguments, inDirectory: home.path)
                    try check(result == .nonZeroExit(1), "Fresh daemon with API off refuses amx \(command[0])")
                }
                runtime.discardSurface(for: frontPane.id)
                let retained = try await mount(frontPane, workspace: front)
                try check(retained == original, "Native attach reuses the managed daemon with API off")

                let standalone = await amx.runDetailed(
                    arguments: ["create", legacy.terminalSessionID.rawValue, "/bin/sh"], inDirectory: home.path
                )
                try check(standalone.completeData != nil, "Create a standalone daemon without a managed key")
                let listed = await AmxBackend.listSessions().first { $0.id == legacy.terminalSessionID }
                let legacyAttach = try await mount(legacy, workspace: legacyWorkspace)
                let noticeDeadline = ContinuousClock.now.advanced(by: .seconds(3))
                while runtime.restartedSessionNotices[legacy.id] == nil, ContinuousClock.now < noticeDeadline {
                    try await Task.sleep(for: .milliseconds(25))
                }
                let history = await amx.runDetailed(arguments: ["history", legacy.terminalSessionID.rawValue], inDirectory: home.path)
                try check(
                    listed?.daemonPID == Int32(exactly: legacyAttach.pid) && history.completeData != nil
                        && runtime.restartedSessionNotices[legacy.id]?.kind == .unmanaged,
                    "A retained standalone daemon keeps its identity and history and shows restart guidance"
                )
                runtime.cachedSurfaceView(for: legacy.id)?.sendText("echo")
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
                try check(
                    runtime.restartedSessionNotices[legacy.id]?.kind == .unmanaged,
                    "Pasting into an older session preserves its upgrade notice"
                )
                runtime.discardSurface(for: legacy.id)
            }

            func checkWatchAdmission() async throws {
                runtime.configureCommandBridgeEnabledProvider { false }
                try access.setGloballyEnabled(true)
                let off = try watch("bridge-off", grant: controller.label, name)
                try await off.expectError("command_bridge_required")
                try check(runtime.cachedSurfaceView(for: pane.id) == nil, "Bridge-off watch does not start a shell")

                runtime.configureCommandBridgeEnabledProvider { true }
                let noSurface = try watch("no-surface", grant: observer.label, name)
                try await noSurface.expectError("unavailable")
                let ssh = try watch("ssh", grant: controller.label, ["--pane", remote.id.uuidString])
                try await ssh.expectError("unsupported_target")
                try check(
                    runtime.cachedSurfaceView(for: pane.id) == nil && runtime.cachedSurfaceView(for: remote.id) == nil,
                    "Observe and SSH watch leave unmounted panes untouched"
                )
                let outOfScope = try watch("out-of-scope", grant: observer.label, ["--pane", front.activePaneID.uuidString])
                try await outOfScope.expectError("not_found")

            }

            func bootstrapWatch() async throws -> LocalAPIPane {
                let restored = try await call(.list, [])
                guard let restoredTarget = restored.panes?.first(where: { $0.paneID == pane.id }) else {
                    throw E2EFailure(message: "Restored watch target missing from list")
                }
                let bootstrap = try watch(
                    "bootstrap", grant: controller.label, id + ["--target-version", restoredTarget.targetVersion.uuidString]
                )
                try await bootstrap.wait { $0.contains { $0["type"] as? String == "snapshot_end" } }
                let live = try await call(.list, [])
                guard let target = live.panes?.first(where: { $0.paneID == pane.id }) else {
                    throw E2EFailure(message: "Watch target missing from list")
                }
                try check(
                    bootstrap.pane() == target && target.targetVersion != restoredTarget.targetVersion
                        && store.session(id: back.id)?.layout.pane(id: pane.id)?.agentKind == .shell
                        && runtime.cachedSurfaceView(for: pane.id)?.window == nil
                        && store.selectedSessionID == front.id && store.session(id: front.id)?.activePaneID == front.activePaneID,
                    "Pinned Control watch starts a restored Codex pane headlessly and returns its new shell target"
                )

                try await send("printf 'FIXTURE_%s:%s\\n' \"$SHELL\" \"$HOME\"")
                let isolatedShell = Data("FIXTURE_/bin/sh:\(home.path)".utf8)
                try await bootstrap.wait { WatchChild.bytes("output", in: $0).range(of: isolatedShell) != nil }
                try await send("printf 'SNAPSHOT_%s\\n' MARKER")
                try await bootstrap.wait { WatchChild.bytes("output", in: $0).range(of: Data("SNAPSHOT_MARKER".utf8)) != nil }
                bootstrap.process.terminate()
                try await bootstrap.process.waitUntilExitEventually(deadline: .seconds(2))

                let stale = try watch("stale", grant: observer.label, id + ["--target-version", UUID().uuidString])
                try await stale.expectError("stale_target")

                return target
            }

            func checkWatchCapacity(_ target: LocalAPIPane) async throws -> ([WatchChild], WatchChild) {
                let pin = id + ["--target-version", target.targetVersion.uuidString]
                let streams = try (0..<4).map { try watch("stream-\($0)", grant: observer.label, $0 == 0 ? name : pin) }
                for stream in streams {
                    try await stream.wait { $0.contains { $0["type"] as? String == "snapshot_end" } }
                }
                let extra = try watch("busy", grant: controller.label, pin)
                try await extra.expectError("endpoint_busy")
                let ordinary = try await call(.list, [])
                try check(ordinary.panes?.contains(target) == true, "Full watch capacity leaves one-shot requests available")
                try check(
                    streams[0].snapshot().range(of: Data("SNAPSHOT_MARKER".utf8)) != nil,
                    "Observe starts with the zmx snapshot"
                )

                try await Task.sleep(for: .milliseconds(5250))
                try await send("printf 'LIVE_%s\\377\\000\\033[0m\\n' BYTES")
                let bytes = Data("LIVE_BYTES".utf8) + Data([255, 0, 27, 91, 48, 109])
                try await streams[0].wait { WatchChild.bytes("output", in: $0).range(of: bytes) != nil }
                try check(streams[0].pane() == target, "Watch sends binary-safe live output past the one-shot deadline")

                streams[0].process.terminate()
                try await streams[0].process.waitUntilExitEventually(deadline: .seconds(2))
                let replacement = try watch("recovered-slot", grant: controller.label, pin)
                try await replacement.wait { $0.contains { $0["type"] as? String == "snapshot_end" } }
                try check(replacement.process.isRunning, "An idle disconnect releases watch capacity")

                let slow = streams[1]
                guard slow.process.suspend() else { throw E2EFailure(message: "Could not pause the slow watch helper") }
                do {
                    defer { _ = slow.process.resume() }
                    try await send("/usr/bin/yes line | /usr/bin/head -c 262144; /bin/sleep 2; printf 'FLOOD_%s\\n' DONE")
                    try await replacement.wait { WatchChild.bytes("output", in: $0).range(of: Data("FLOOD_DONE".utf8)) != nil }
                }
                try await slow.expectError("transport_failure")
                try check(replacement.process.isRunning, "A stalled watch drops while a draining watch receives later output")

                return (streams, replacement)
            }

            func checkScopeChanges(_ target: LocalAPIPane, streams: [WatchChild], replacement: WatchChild) async throws {
                let pin = id + ["--target-version", target.targetVersion.uuidString]
                try await send("printf 'IDLE_%s\\n' READY; /bin/sleep 20")
                for stream in [replacement] + streams.dropFirst(2) {
                    try await stream.wait { WatchChild.bytes("output", in: $0).range(of: Data("IDLE_READY".utf8)) != nil }
                }
                try access.updateAgentGrant(connectionID: observer.id, level: .observe, scope: .workspace(front.id))
                for stream in streams.dropFirst(2) { try await stream.expectError("transport_failure") }
                try check(replacement.process.isRunning, "An idle scope change cuts only that agent's watches")
                let revoked = try access.registerAgent(name: "Revoked", scope: .workspace(back.id))
                let revokedStream = try watch("revoked", grant: revoked.label, pin)
                try await revokedStream.wait { $0.contains { $0["type"] as? String == "snapshot_end" } }
                try access.revoke(connectionID: revoked.id)
                try await revokedStream.expectError("transport_failure")
                try check(replacement.process.isRunning, "Revoking an agent cuts its live watch")

                guard store.movePaneToNewWorkspace(id: pane.id, in: back.id) != nil,
                    let moved = store.sessionIDContainingPane(pane.id), moved != back.id,
                    store.returnPaneToSourceWorkspace(sessionID: moved)
                else { throw E2EFailure(message: "Could not move the watched pane away and back") }
                try await replacement.expectError("transport_failure")
                let latest = try await call(.list, [])
                guard let movedTarget = latest.panes?.first(where: { $0.paneID == pane.id }) else {
                    throw E2EFailure(message: "Moved pane missing from list")
                }
                try check(movedTarget.targetVersion != target.targetVersion, "An idle watch ends when a pane moves away and back")
            }

            func checkWatchTeardown() async throws {
                let global = try watch("global-off", grant: controller.label, id)
                try await global.wait { $0.contains { $0["type"] as? String == "snapshot_end" } }
                try access.setGloballyEnabled(false)
                try await global.expectError("transport_failure")
                let stopped = try await call(.list, [])
                try check(stopped.error == .appUnavailable, "Global off cuts an idle watch and removes the socket")
                try access.setGloballyEnabled(true)
                let exiting = try watch("clean-exit", grant: controller.label, id)
                try await exiting.wait { $0.contains { $0["type"] as? String == "snapshot_end" } }
                let interrupt = try await call(.key, id + ["--key", "ctrl-c"])
                guard interrupt.error == nil else { throw E2EFailure(message: "Could not interrupt the idle shell probe") }
                try await beginWatchedExit(exiting, pane: pane, releaseName: "release-shell-exit")
                try await exiting.expectCleanEnd()

                let reloading = try watch("reload-during-exit", grant: controller.label, ["--pane", reloadPane.id.uuidString])
                try await reloading.wait { $0.contains { $0["type"] as? String == "snapshot_end" } }
                try await beginWatchedExit(reloading, pane: reloadPane, releaseName: "release-reload-exit")
                runtime.reload()
                try check(
                    store.session(id: back.id)?.layout.pane(id: reloadPane.id) == nil
                        && store.session(id: back.id)?.layout.pane(id: remote.id) != nil,
                    "Reload during clean-exit watch drain closes the exited pane and keeps its sibling"
                )

                let token = try LocalAPIAgentToken.load(name: controller.label, supportDirectory: profile.supportDirectoryURL)
                let closeRequest = LocalAPIRequest(
                    profile: profile.environmentValue, operation: .close, connectionID: token.connectionID,
                    credential: token.credential, paneID: remote.id
                )
                do {
                    _ = try await Task.detached {
                        try LocalAPIClient.watch(closeRequest, accepted: { _ in }, receive: { _ in })
                    }.value
                    throw E2EFailure(message: "Watch client accepted a close request")
                } catch LocalAPIError.invalidRequest {
                    try check(
                        store.session(id: back.id)?.layout.pane(id: remote.id) != nil,
                        "Watch client rejects a Control close request before it can close the pane"
                    )
                }
            }
        }
    }

    fileprivate extension LocalAPIE2E.WatchJourney {
        func mount(_ pane: TerminalPane, workspace: TerminalSession) async throws -> AmxDaemonIncarnation {
            let surface = runtime.surfaceView(
                sessionStore: store, session: workspace, pane: pane,
                enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false
            )
            surface.createSurfaceIfNeeded()
            let bridge = surface.commandBridgeEnactor
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            repeat {
                if let incarnation = bridge.respawnLedger.lastIncarnation { return incarnation }
                try await Task.sleep(for: .milliseconds(25))
            } while ContinuousClock.now < deadline
            throw E2EFailure(message: "Expected a real daemon attach for \(pane.title)")
        }

        func beginWatchedExit(_ stream: WatchChild, pane: TerminalPane, releaseName: String) async throws {
            let release = artifact.appendingPathComponent(releaseName)
            let waitForRelease = ShellWait.untilExists(path: release.path, seconds: 5)
            try await send(
                "printf 'EXIT_%s\\n' READY; { \(waitForRelease); } || exit 2; printf 'EXIT_%s\\n' FINAL; exit 0", to: pane.id
            )
            try await stream.wait { WatchChild.bytes("output", in: $0).range(of: Data("EXIT_READY".utf8)) != nil }
            guard let view = runtime.cachedSurfaceView(for: pane.id),
                let channel = view.commandBridgeEnactor.statusChannel, let watcher = view.commandBridgeEnactor.statusWatcher
            else { throw E2EFailure(message: "Missing the exiting shell's status feed") }
            try LocalAPIE2E.drainCleanExitBeforeWatchWrites(release: release, channel: channel, watcher: watcher)
            guard view.commandBridgeEnactor.exitProbeInFlight, view.surface != nil else {
                throw E2EFailure(message: "Clean exit did not start draining the active watch")
            }
        }
    }

    @MainActor private struct WatchChild {
        let process: Process
        let output: URL

        init(helper: String, profile: String, grant: String, args: [String], artifact: URL, label: String) throws {
            output = artifact.appendingPathComponent(label + ".ndjson")
            try Data().write(to: output)
            let file = try FileHandle(forWritingTo: output)
            defer { try? file.close() }
            process = Process()
            process.executableURL = URL(fileURLWithPath: helper)
            process.arguments = ["--profile", profile, "--agent", grant, "watch"] + args
            process.standardOutput = file
            try process.run()
        }

        private func frames() -> [[String: Any]] {
            guard let data = try? Data(contentsOf: output) else { return [] }
            return data.split(separator: 10).compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
        }

        func pane() -> LocalAPIPane? {
            guard let pane = frames().first?["pane"], let data = try? JSONSerialization.data(withJSONObject: pane) else { return nil }
            return try? LocalAPIContract.decoder().decode(LocalAPIPane.self, from: data)
        }

        func snapshot() -> Data { Self.bytes("snapshot", in: frames()) }

        static func bytes(_ type: String, in frames: [[String: Any]]) -> Data {
            frames.reduce(into: Data()) { result, frame in
                if frame["type"] as? String == type, let data = frame["data"] as? String, let decoded = Data(base64Encoded: data) {
                    result.append(decoded)
                }
            }
        }

        func wait(until check: ([[String: Any]]) -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(6))
            repeat {
                if check(frames()) { return }
                guard process.isRunning else { break }
                try await Task.sleep(for: .milliseconds(25))
            } while ContinuousClock.now < deadline
            throw E2EFailure(message: "Expected stream frame in \(output.lastPathComponent)")
        }

        func expectCleanEnd() async throws {
            try await process.waitUntilExitEventually(deadline: .seconds(3))
            let received = frames()
            guard process.terminationReason == .exit, process.terminationStatus == 0, received.last?["type"] as? String == "end",
                Self.bytes("output", in: received).range(of: Data("EXIT_FINAL".utf8)) != nil
            else {
                throw E2EFailure(
                    message:
                        "Expected final shell output and end with exit 0 in \(output.lastPathComponent), got exit \(process.terminationStatus)"
                )
            }
            print("PASS: Clean shell exit delivers final output, then end, and exits 0")
        }

        func expectError(_ error: String) async throws {
            do {
                try await process.waitUntilExitEventually(deadline: .seconds(2))
            } catch let waitError {
                throw E2EFailure(message: "Expected \(error) in \(output.lastPathComponent), but the helper did not exit: \(waitError)")
            }
            let actual = frames().last?["error"] as? String
            guard process.terminationStatus == 1, actual == error else {
                throw E2EFailure(message: "Expected \(error) in \(output.lastPathComponent), got \(actual ?? "no error")")
            }
        }
    }
#endif
