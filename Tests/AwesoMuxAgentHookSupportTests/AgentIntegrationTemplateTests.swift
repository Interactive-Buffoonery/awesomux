import AwesoMuxTestSupport
import Foundation
import Testing

@Suite
struct AgentIntegrationTemplateTests {

    @Test
    func openCodeTemplateRoutesOnlyRootLifecycleEvents() throws {
        let template = try Self.contents(
            of: "Resources/AgentIntegrations/open_code/awesomux-opencode-status.js.template"
        )
        let fixtureURL = try Self.packageRootURL()
            .appendingPathComponent("Tests/Fixtures/opencode-session-routing-events.json")
        let fixtureData = try Data(contentsOf: fixtureURL)
        let fixtures = try JSONDecoder().decode([OpenCodeRoutingFixture].self, from: fixtureData)

        #expect(
            fixtures.map(\.name) == [
                "root lifecycle",
                "child lifecycle",
                "unknown lifecycle",
                "missing ID lifecycle",
                "out-of-order child lifecycle",
                "child lifecycle after tracking pressure",
                "root permission bus events",
                "child permission bus events",
            ])

        let temporaryDirectory = try TemporaryDirectory(prefix: "awesomux-opencode-routing")
        defer { withExtendedLifetime(temporaryDirectory) {} }
        let harnessURL = temporaryDirectory.url.appendingPathComponent("routing-harness.mjs")
        try Data((template + Self.openCodeRoutingHarness).utf8).write(to: harnessURL)

        let node = try #require(
            Self.executableOnPath("node"),
            "Node is required to evaluate the bundled OpenCode status template"
        )
        let process = Process()
        process.executableURL = node
        process.arguments = [harnessURL.path, fixtureURL.path]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "AWESOMUX_AGENT_EVENT_PROTOCOL": "awesomux-agent-v1",
            "AWESOMUX_AGENT_EVENT_FILE": "/tmp/awesomux-routing-test-events.jsonl",
            "AWESOMUX_AGENT_HOOK": "awesoMuxAgentHook",
        ]) { _, new in new }
        let output = try captureOutput(of: process)
        try #require(process.terminationStatus == 0, "Node routing harness failed: \(output.stderr)")

        let outputs = try JSONDecoder().decode([OpenCodeRoutingOutput].self, from: Data(output.stdout.utf8))
        #expect(outputs.map(\.name) == fixtures.map(\.name))
        for fixture in fixtures {
            let output = try #require(outputs.first { $0.name == fixture.name })
            #expect(output.emitted == fixture.expected)
        }
    }

    @Test(arguments: ["open_code", "pi"])
    func templateEmitsOnlyAllowedPayloadKeys(provider: String) throws {
        let directory = try TemporaryDirectory(prefix: "awesomux-hook-payload")
        defer { withExtendedLifetime(directory) {} }
        let relativePath =
            provider == "pi"
            ? "pi/awesomux-pi-status.ts.template"
            : "open_code/awesomux-opencode-status.js.template"
        let templateURL = directory.url.appendingPathComponent(provider == "pi" ? "extension.ts" : "extension.mjs")
        try Data(Self.contents(of: "Resources/AgentIntegrations/" + relativePath).utf8).write(to: templateURL)
        let harnessURL = directory.url.appendingPathComponent("allowlist.mjs")
        try Data(Self.payloadAllowlistHarness.utf8).write(to: harnessURL)
        let node = try #require(Self.executableOnPath("node"), "Node 22.6+ is required")
        let process = Process()
        process.executableURL = node
        process.arguments = ["--experimental-strip-types", harnessURL.path, templateURL.path, provider]
        let output = try captureOutput(of: process)
        #expect(process.terminationStatus == 0, "payload allowlist failed: \(output.stderr)")
    }

    @Test
    func piTemplateBoundsHungHelpersAndPreservesNormalEvents() throws {
        let root = try Self.packageRootURL()
        let temporaryDirectory = try TemporaryDirectory(prefix: "awesomux-pi-timeout")
        defer { withExtendedLifetime(temporaryDirectory) {} }
        let templateURL = temporaryDirectory.url.appendingPathComponent("extension.ts")
        let template = try Self.contents(
            of: "Resources/AgentIntegrations/pi/awesomux-pi-status.ts.template"
        )
        try Data(template.utf8).write(to: templateURL)
        let node = try #require(
            Self.executableOnPath("node"),
            "Node 22.6 or newer is required to evaluate the bundled Pi status template"
        )
        let capabilityProbe = Process()
        capabilityProbe.executableURL = node
        capabilityProbe.arguments = ["--experimental-strip-types", "--eval", ""]
        let probeOutput = try captureOutput(of: capabilityProbe)
        try #require(
            capabilityProbe.terminationStatus == 0,
            "Node at \(node.path) must support --experimental-strip-types (Node 22.6+): \(probeOutput.stderr)"
        )
        let process = Process()
        process.executableURL = node
        process.arguments = [
            "--experimental-strip-types",
            root.appendingPathComponent("Tests/Fixtures/pi-hook-timeout.mjs").path,
            templateURL.path,
        ]
        let output = try captureOutput(of: process)
        #expect(process.terminationStatus == 0, "Pi timeout harness failed: \(output.stderr)")
    }

    private static func contents(of relativePath: String) throws -> String {
        let root = try packageRootURL()
        let url = root.appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private static func packageRootURL() throws -> URL {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let manifest = root.appendingPathComponent("Package.swift")
        try #require(
            FileManager.default.fileExists(atPath: manifest.path),
            "Package.swift not found at \(manifest.path); the test file likely moved depth"
        )
        return root
    }

    private static func executableOnPath(_ name: String) -> URL? {
        guard let path = ProcessInfo.processInfo.environment["PATH"] else {
            return nil
        }
        for directory in path.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    private static let payloadAllowlistHarness = #"""
        import assert from "node:assert/strict"
        import childProcess from "node:child_process"
        import { EventEmitter } from "node:events"
        import { syncBuiltinESMExports } from "node:module"
        import { pathToFileURL } from "node:url"

        const emitted = []
        let expectedKeys = ["hook_event_name", "session_id"]
        const secrets = Object.fromEntries([
            "prompt", "args", "input", "output", "messages", "payload", "result",
            "systemPrompt", "cwd", "filePath", "model", "toolInput", "toolResult"
        ].map(key => [key, `private-${key}`]))
        const capture = (text) => {
            const payload = JSON.parse(text)
            assert.deepEqual(Object.keys(payload).sort(), expectedKeys)
            emitted.push(payload)
        }
        process.env.AWESOMUX_AGENT_EVENT_PROTOCOL = "awesomux-agent-v1"
        process.env.AWESOMUX_AGENT_EVENT_FILE = "/unused/allowlist.jsonl"
        childProcess.spawn = () => {
            const child = new EventEmitter()
            child.stdin = new EventEmitter()
            child.stdin.end = text => { capture(text); queueMicrotask(() => child.emit("close", 0)) }
            child.kill = () => { throw new Error("unexpected timeout") }
            return child
        }
        syncBuiltinESMExports()
        const template = await import(pathToFileURL(process.argv[2]))
        if (process.argv[3] === "pi") {
            for (const [version, settled] of [[undefined, false], ["0.80.3", false], ["0.80.4+build.1", true], ["0.80.5-beta.2", true]]) {
                const events = new Set()
                template.registerPiStatus({ on: name => events.add(name) }, version)
                assert.equal(events.has("agent_settled"), settled, version)
            }
            const handlers = new Map()
            template.registerPiStatus({ on: (name, callback) => handlers.set(name, callback) }, "0.80.4")
            for (const callback of handlers.values()) {
                await callback(secrets, { ...secrets, sessionManager: { getSessionId: () => "session", getContextUsage: () => secrets } })
            }
            assert.equal(emitted.length, 6)
            const ctx = { sessionManager: { getSessionId: () => "session" } }
            for (const [attempts, aborted, expected] of [
                [["error", "stop"], false, "Stop"],
                [["error", "error"], false, "StopFailure"],
                [["stop", "stop"], false, "Stop"],
                [["error"], true, "Stop"],
                [["error", null], false, "StopFailure"],
            ]) {
                const before = emitted.length
                for (const stopReason of attempts) {
                    const messages = stopReason ? [{ role: "assistant", stopReason }] : []
                    if (attempts.includes(null)) messages.push({ role: "toolResult" })
                    await handlers.get("agent_end")({ messages }, ctx)
                    assert.equal(emitted.length, before, "agent_end must wait for retries and follow-ups")
                }
                await handlers.get("agent_settled")({ aborted }, ctx)
                assert.deepEqual(emitted.slice(before).map(event => event.hook_event_name), [expected])
            }
            assert(emitted.every(payload => payload.session_id === "session"))
        } else {
            const shell = (_strings, ...values) => ({ quiet: async () => {
                const response = values.find(value => value instanceof Response)
                assert(response)
                capture(await response.text())
            } })
            const handlers = await template.AwesoMuxOpenCodeStatus({ $: shell })
            for (const type of ["session.created", "session.idle", "session.error", "permission.asked", "permission.replied"]) {
                await handlers.event({ event: { ...secrets, type, properties: { ...secrets, info: { ...secrets, id: "session" }, sessionID: "session" } } })
            }
            for (const name of ["chat.message", "permission.ask", "tool.execute.before", "tool.execute.after"]) {
                expectedKeys = name === "chat.message"
                    ? ["hook_event_name", "session_id"] : ["hook_event_name"]
                await handlers[name]({ ...secrets, sessionID: "session" }, secrets)
            }
            assert.equal(emitted.length, 9)
        }
        """#

    private static let openCodeRoutingHarness = #"""

        import { readFileSync } from "node:fs"

        const fixtures = JSON.parse(readFileSync(process.argv[2], "utf8"))
        const outputs = []
        const lifecycleEventTypes = new Set(["session.created", "session.idle", "session.error"])
        const permissionEventTypes = new Set(["permission.asked", "permission.replied"])

        for (const fixture of fixtures) {
            if (!Array.isArray(fixture.steps) || fixture.steps.length === 0) {
                throw new Error(`routing fixture ${fixture.name} has no steps`)
            }
            const emitted = []
            const capture = (_strings, ...values) => ({
                quiet: async () => {
                    const response = values.find((value) => value instanceof Response)
                    if (!response) {
                        throw new Error("awesoMux hook invocation did not include a Response payload")
                    }
                    emitted.push(JSON.parse(await response.text()))
                },
            })
            const handlers = await AwesoMuxOpenCodeStatus({ $: capture })

            for (const step of fixture.steps) {
                if (step.repeatChildSessionCreated !== undefined) {
                    if (Object.keys(step).length !== 1) {
                        throw new Error(`routing fixture ${fixture.name} mixes repeat and event fields`)
                    }
                    if (!Number.isInteger(step.repeatChildSessionCreated) || step.repeatChildSessionCreated < 1) {
                        throw new Error(`routing fixture ${fixture.name} has an invalid child repeat`)
                    }
                    for (let index = 0; index < step.repeatChildSessionCreated; index += 1) {
                        await handlers.event({
                            event: {
                                type: "session.created",
                                properties: {
                                    info: { id: `filler-child-${index}`, parentID: "root-session" },
                                },
                            },
                        })
                    }
                    continue
                }
                if (step.handler === "event") {
                    const allowedStepKeys = new Set(["handler", "input", "allowMissingSessionID"])
                    if (Object.keys(step).some((key) => !allowedStepKeys.has(key))) {
                        throw new Error(`routing fixture ${fixture.name} has unknown event fields`)
                    }
                    if (!lifecycleEventTypes.has(step.input?.type)
                        && !permissionEventTypes.has(step.input?.type)
                        || typeof step.input.properties !== "object"
                        || step.input.properties === null
                        || Array.isArray(step.input.properties)) {
                        throw new Error(`routing fixture ${fixture.name} has an invalid lifecycle event`)
                    }
                    const sessionID = step.input.properties.info?.id
                        ?? step.input.properties.sessionID
                    if (step.allowMissingSessionID !== true && typeof sessionID !== "string") {
                        throw new Error(`routing fixture ${fixture.name} has a lifecycle event without an ID`)
                    }
                    if (step.allowMissingSessionID === true
                        && (step.input.type === "session.created" || sessionID !== undefined)) {
                        throw new Error(`routing fixture ${fixture.name} expected a missing lifecycle ID`)
                    }
                    if (permissionEventTypes.has(step.input.type)
                        && typeof step.input.properties.sessionID !== "string") {
                        throw new Error(`routing fixture ${fixture.name} has a permission event without sessionID`)
                    }
                    await handlers.event({ event: step.input })
                    continue
                }
                if (Object.keys(step).some((key) => key !== "handler" && key !== "input")) {
                    throw new Error(`routing fixture ${fixture.name} has unknown handler fields`)
                }
                if (step.handler !== "chat.message" || typeof step.input?.sessionID !== "string") {
                    throw new Error(`routing fixture ${fixture.name} has an invalid handler`)
                }
                await handlers[step.handler](step.input)
            }

            outputs.push({ name: fixture.name, emitted })
        }

        process.stdout.write(JSON.stringify(outputs))
        """#

    private struct OpenCodeRoutingFixture: Decodable {
        let name: String
        let expected: [OpenCodeHookEmission]
    }

    private struct OpenCodeRoutingOutput: Decodable {
        let name: String
        let emitted: [OpenCodeHookEmission]
    }

    private struct OpenCodeHookEmission: Decodable, Equatable {
        let hookEventName: String
        let sessionID: String?

        init(from decoder: Decoder) throws {
            let raw = try decoder.container(keyedBy: OpenCodeHookEmissionKey.self)
            let allowedKeys = Set(CodingKeys.allCases.map(\.rawValue))
            let unexpectedKeys = Set(raw.allKeys.map(\.stringValue)).subtracting(allowedKeys)
            guard unexpectedKeys.isEmpty else {
                throw DecodingError.dataCorrupted(
                    .init(
                        codingPath: decoder.codingPath,
                        debugDescription: "Unexpected OpenCode hook payload keys: \(unexpectedKeys.sorted())"
                    ))
            }

            let values = try decoder.container(keyedBy: CodingKeys.self)
            hookEventName = try values.decode(String.self, forKey: .hookEventName)
            sessionID = try values.decodeIfPresent(String.self, forKey: .sessionID)
        }

        enum CodingKeys: String, CodingKey, CaseIterable {
            case hookEventName = "hook_event_name"
            case sessionID = "session_id"
        }
    }

    private struct OpenCodeHookEmissionKey: CodingKey {
        let stringValue: String
        let intValue: Int?

        init?(stringValue: String) {
            self.stringValue = stringValue
            intValue = nil
        }

        init?(intValue: Int) {
            stringValue = String(intValue)
            self.intValue = intValue
        }
    }
}
