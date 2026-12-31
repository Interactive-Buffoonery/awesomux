#if PANE_IO_E2E
    import AppKit
    import AwesoMuxBridgeProtocol
    import AwesoMuxCore
    import AwesoMuxLocalAPI
    import AwesoMuxLocalAPIAccess
    @testable import awesoMux

    extension LocalAPIE2E {
        @available(macOS 26.0, *)
        @MainActor static func runPaneIOScenarios(helper: String, artifact: URL) async throws -> [String] {
            var checks: [String] = []
            func check(_ condition: Bool, _ name: String) throws {
                guard condition else { throw E2EFailure(message: name) }
                checks.append(name)
                print("PASS: \(name)")
            }

            try preparePaneEnvironment(artifact)
            _ = NSApplication.shared
            let runtime = GhosttyRuntime()
            guard runtime.isReady else { throw E2EFailure(message: "Ghostty runtime did not initialize") }
            defer { runtime.discardAllSurfaces() }
            let profile = "development:" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
            let front = TerminalSession(title: "Front", workingDirectory: artifact.path)
            let pane = TerminalPane(
                title: "Worker", isTitleUserEdited: true, workingDirectory: artifact.path, agentKind: .codex, executionPlan: .local
            )
            let remote = TerminalPane(
                title: "Remote", isTitleUserEdited: true, workingDirectory: artifact.path,
                executionPlan: .ssh(SSHExecution(target: RemoteTarget(parsing: "pane-io.invalid")!))
            )
            let back = TerminalSession(
                title: "Back", workingDirectory: artifact.path,
                layout: .split(TerminalSplit(orientation: .horizontal, first: .pane(pane), second: .pane(remote)))
            )
            let store = SessionStore(groups: [SessionGroup(name: "Pane I/O E2E", sessions: [front, back])])
            store.selectedSessionID = front.id

            let supportDirectory = try fixtureSupportDirectory(profile)
            let access = LocalAPIAccessStore(profile: profile, supportDirectoryURL: supportDirectory)
            defer { access.relinquishAuthority() }
            let observer = try access.registerAgent(name: "Pane observer", scope: .workspace(back.id))
            let controller = try access.registerAgent(name: "Pane controller", level: .control, scope: .workspace(back.id))
            try access.setGloballyEnabled(true)
            let probe = ReadProbe()
            let server = try startPaneServer(profile: profile, access: access, store: store, runtime: runtime, probe: probe)
            defer { server.stop() }

            let scenario = PaneIOJourney(
                helper: helper, profile: profile, artifact: artifact, pane: pane, remote: remote, front: front, back: back, store: store,
                runtime: runtime, access: access, controller: controller, observer: observer, probe: probe, check: check)
            let target = try await scenario.checkHeadlessAccess()
            try await scenario.checkPaste(target)
            try await scenario.checkKeyDelivery()
            try await scenario.checkReadRaces(target)
            try await scenario.checkPromptHandling(target)
            return checks
        }

        @available(macOS 26.0, *)
        @MainActor private static func startPaneServer(
            profile: String, access: LocalAPIAccessStore, store: SessionStore, runtime: GhosttyRuntime, probe: ReadProbe
        ) throws -> LocalAPIServer {
            let authorization = access.runtimeAuthority.provider
            let server = try LocalAPIServer(profile: profile, authorization: authorization) { request, instance, lease in
                store.bindLocalAPIInstance(instance)
                guard let operation = LocalAPIOperation(rawValue: request.operation), operation.isPaneIO else {
                    return LocalAPIResponse(requestID: request.requestID, error: .unsupportedOperation)
                }
                let mutation = probe.duringRead
                probe.duringRead = nil
                let read = Task.immediate { @MainActor in
                    await LocalAPIService.paneIOResponse(
                        request, operation: operation, instance: instance, lease: lease,
                        authorization: authorization, store: store, runtime: runtime
                    )
                }
                if let mutation {
                    // The task entered the coordinator inline. Its continuation cannot return
                    // to the main actor until this callback has been registered.
                    var mutationResult: Result<Void, any Error>?
                    let scheduled = runtime.scrollbackReadCoordinator.deferReload {
                        mutationResult = Result { try mutation() }
                    }
                    let response = await read.value
                    guard scheduled, case .success? = mutationResult else {
                        return LocalAPIResponse(requestID: request.requestID, error: .transportFailure)
                    }
                    probe.capture = response
                    return response
                }
                return await read.value
            }
            server.start()
            return server
        }

        @MainActor private static func preparePaneEnvironment(_ artifact: URL) throws {
            let manager = FileManager.default
            let home = artifact.appendingPathComponent("home", isDirectory: true).resolvingSymlinksInPath()
            let appSupport = try manager.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
            )
            guard appSupport.resolvingSymlinksInPath().path.hasPrefix(home.path + "/"),
                let shellHome = ProcessInfo.processInfo.environment["HOME"],
                URL(fileURLWithPath: shellHome).resolvingSymlinksInPath().path == home.path,
                let configHome = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"],
                URL(fileURLWithPath: configHome).resolvingSymlinksInPath().path == artifact.resolvingSymlinksInPath().path
            else {
                throw E2EFailure(message: "Run --pane-io with isolated HOME, CFFIXED_USER_HOME and XDG_CONFIG_HOME")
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
        }

        @MainActor private final class ReadProbe {
            var duringRead: (() throws -> Void)?
            var capture: LocalAPIResponse?
        }

        @available(macOS 26.0, *)
        @MainActor private struct PaneIOJourney {
            let helper: String
            let profile: String
            let artifact: URL
            let pane: TerminalPane
            let remote: TerminalPane
            let front: TerminalSession
            let back: TerminalSession
            let store: SessionStore
            let runtime: GhosttyRuntime
            let access: LocalAPIAccessStore
            let controller: LocalAPIConnectionGrant
            let observer: LocalAPIConnectionGrant
            let probe: ReadProbe
            let check: @MainActor (Bool, String) throws -> Void

            func call(
                _ operation: LocalAPIOperation, _ options: [String] = [],
                target: [String] = ["--name", "Worker"], as grant: LocalAPIConnectionGrant? = nil
            ) async throws -> LocalAPIResponse {
                try await LocalAPIE2E.callHelper(
                    helper: helper, profile: profile, name: (grant ?? controller).label, operation: operation,
                    extra: target + options
                )
            }
            func readUntil(_ marker: String) async throws -> LocalAPIResponse {
                let deadline = ContinuousClock.now.advanced(by: .seconds(4))
                repeat {
                    let response = try await call(.read, as: observer)
                    if response.text?.contains(marker) == true { return response }
                    try await Task.sleep(for: .milliseconds(25))
                } while ContinuousClock.now < deadline
                throw E2EFailure(message: "Terminal output did not include \(marker)")
            }

            func checkHeadlessAccess() async throws -> LocalAPIPane {
                let unavailable = try await call(.read, as: observer)
                try check(
                    unavailable.error == .unavailable && runtime.cachedSurfaceView(for: pane.id) == nil,
                    "Observe read leaves a surface-less pane unavailable"
                )
                let restoredVersion = try store.localAPIPane(pane, workspaceID: back.id).targetVersion
                let headless = try await call(.read, ["--target-version", restoredVersion.uuidString])
                guard let target = headless.pane else { throw E2EFailure(message: "headless read omitted the target") }
                try check(
                    headless.error == nil && target.paneID == pane.id && target.targetVersion != restoredVersion
                        && runtime.cachedSurfaceView(for: pane.id)?.surface != nil
                        && runtime.cachedSurfaceView(for: pane.id)?.window == nil
                        && store.selectedSessionID == front.id && store.session(id: front.id)?.activePaneID == front.activePaneID,
                    "Control creates an unmounted surface, preserves selection and returns the new shell version"
                )

                let ssh = try await call(.read, target: ["--pane", remote.id.uuidString])
                try check(
                    ssh.error == .unsupportedTarget && runtime.cachedSurfaceView(for: remote.id) == nil,
                    "Control refuses SSH panes before creating a surface"
                )

                let deniedPaste = try await call(.paste, ["--text", "blocked"], as: observer)
                try check(deniedPaste.error == .permissionDenied, "Observe cannot paste")
                let deniedKey = try await call(.key, ["--key", "enter"], as: observer)
                try check(deniedKey.error == .permissionDenied, "Observe cannot send a key")

                let bound = try await call(.key, ["--key", "escape"])
                try check(bound.error == .permissionDenied, "a configured Ghostty binding is refused")
                let unknown = try await call(.key, ["--key", "cmd-q"])
                try check(unknown.error == .invalidRequest, "a key outside the allowlist is refused")
                return target
            }

            func checkPaste(_ target: LocalAPIPane) async throws {
                let paste = try await call(.paste, ["--text", "printf 'PANE_%s\\n' IO > .pane-io && cat .pane-io"])
                let enter = try await call(.key, ["--key", "enter"])
                let observed = try await readUntil("PANE_IO")
                let marker = artifact.appendingPathComponent(".pane-io")
                try check(
                    paste.pane == target && enter.pane == target
                        && (try? String(contentsOf: marker, encoding: .utf8)) == "PANE_IO\n",
                    "Control paste and Enter reach the local shell through its surface"
                )
                try check(
                    observed.pane == target && observed.truncated == false,
                    "Observe reads complete terminal output and target identity"
                )
            }

            func checkKeyDelivery() async throws {
                let keyBytes = "\u{1b}[99;5u\u{1b}[99;1:3u\u{1b}[100;5u\u{1b}[100;1:3u"
                // Kitty event reporting makes both modifier transitions observable on the PTY.
                let keyProbe = """
                    saved=$(stty -g); stty raw -echo; printf '\\033[>11uKEYS_%s\\r\\n' READY; \
                    dd bs=1 count=\(keyBytes.utf8.count) of=.pane-keys 2>/dev/null; \
                    stty "$saved"; printf '\\033[<uKEYS_%s\\n' DONE
                    """
                _ = try await call(.paste, ["--text", keyProbe])
                _ = try await call(.key, ["--key", "enter"])
                _ = try await readUntil("KEYS_READY")
                _ = try await call(.key, ["--key", "ctrl-c"])
                _ = try await call(.key, ["--key", "ctrl-d"])
                _ = try await readUntil("KEYS_DONE")
                try check(
                    (try? Data(contentsOf: artifact.appendingPathComponent(".pane-keys"))) == Data(keyBytes.utf8),
                    "Ctrl-C and Ctrl-D press with Ctrl and release without it"
                )

                _ = try await call(
                    .paste, ["--text", "i=0; while [ $i -lt 800 ]; do printf '%040d\\n' \"$i\"; i=$((i+1)); done; printf 'TAIL_%s\\n' IO"])
                _ = try await call(.key, ["--key", "enter"])
                let tail = try await readUntil("TAIL_IO")
                try check(
                    tail.truncated == true
                        && tail.text.map { $0.utf8.count <= LocalAPIContract.maximumContextBytes && !$0.contains("PANE_IO") } == true,
                    "Read returns a bounded recent suffix and flags dropped scrollback"
                )

                guard let view = runtime.cachedSurfaceView(for: pane.id) else { throw E2EFailure(message: "Missing shell surface") }
                view.handleCommandFinished(exitCode: 0)
                _ = try await call(.paste, ["--text", "true"])
                let editing = view.shellActivitySnapshot()?.isBusy
                _ = try await call(.key, ["--key", "enter"])
                let submitted = view.shellActivitySnapshot()?.isBusy
                view.handleCommandFinished(exitCode: 0)
                let finished = view.shellActivitySnapshot()?.isBusy
                _ = try await call(.paste, ["--text", "true\n"])
                try check(
                    editing == false && submitted == true && finished == false && view.shellActivitySnapshot()?.isBusy == true,
                    "Headless shells stay idle while editing and become busy on Enter or multiline paste"
                )
            }

            func checkReadRaces(_ target: LocalAPIPane) async throws {
                let pinned = ["--pane", target.paneID.uuidString]
                let version = ["--target-version", target.targetVersion.uuidString]
                probe.duringRead = { store.renamePane(sessionID: back.id, paneID: pane.id, title: "worker") }
                let renamed = try await call(.read, version, target: pinned, as: observer)
                try check(
                    renamed.pane?.name == "worker" && renamed.pane?.targetVersion == target.targetVersion
                        && renamed.text?.contains("TAIL_IO") == true,
                    "An ID read returns the current name after an in-flight rename"
                )

                probe.duringRead = { store.renamePane(sessionID: back.id, paneID: remote.id, title: pane.title) }
                let duplicate = try await call(.read, as: observer)
                try check(
                    duplicate.error == .staleTarget && duplicate.pane == nil && duplicate.text == nil,
                    "A name that becomes ambiguous during read returns stale_target"
                )

                store.renamePane(sessionID: back.id, paneID: remote.id, title: remote.title)
                probe.duringRead = {
                    store.renamePane(sessionID: back.id, paneID: pane.id, title: "Renamed")
                    store.renamePane(sessionID: back.id, paneID: remote.id, title: pane.title)
                }
                let retargeted = try await call(.read, as: observer)
                try check(
                    retargeted.error == .staleTarget && retargeted.pane == nil && retargeted.text == nil,
                    "A name reassigned during read returns stale_target"
                )

                probe.duringRead = {
                    store.applyDetectedAgentState(
                        id: back.id, paneID: pane.id, detectedState: nil, agentKind: .codex, clearsAttention: false
                    )
                }
                let stale = try await call(.read, version, target: pinned, as: observer)
                try check(
                    stale.error == .staleTarget && stale.text == nil && runtime.cachedSurfaceView(for: pane.id)?.surface != nil,
                    "A target version changed during the native read returns stale_target"
                )
            }

            func checkPromptHandling(_ target: LocalAPIPane) async throws {
                let pinned = ["--pane", target.paneID.uuidString]
                for (operation, options) in [(LocalAPIOperation.paste, ["--text", "y"]), (.key, ["--key", "backspace"])] {
                    store.applyDetectedAgentState(
                        id: back.id, paneID: pane.id, detectedState: .needsAttention, agentKind: .claudeCode,
                        clearsAttention: false, unreadNotificationDelta: 1
                    )
                    let refused = try await call(.key, ["--key", "escape"], target: pinned)
                    let pending = store.session(id: back.id)?.layout.pane(id: pane.id)
                    let answer = try await call(operation, options, target: pinned)
                    let answered = store.session(id: back.id)?.layout.pane(id: pane.id)
                    try check(
                        refused.error == .permissionDenied && pending?.agentState == .needsAttention
                            && pending?.unreadNotificationCount == 1
                            && answer.error == nil && answered?.agentState == .thinking && answered?.unreadNotificationCount == 0,
                        "Only accepted \(operation.rawValue) input clears a Claude prompt and unread badge"
                    )
                }

                probe.duringRead = { try access.revoke(connectionID: observer.id) }
                let revoked = try await call(.read, target: pinned, as: observer)
                try check(
                    revoked.error == .permissionDenied && revoked.text == nil
                        && probe.capture?.error == .permissionDenied && probe.capture?.pane == nil && probe.capture?.text == nil,
                    "Revocation during a native read drops the capture and denies the response"
                )
            }
        }
    }
#endif
