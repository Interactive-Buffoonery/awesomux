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

        @MainActor static func drainCleanExitBeforeWatchWrites(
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

    }
#endif
