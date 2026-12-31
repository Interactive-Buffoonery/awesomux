import AwesoMuxTestSupport
import AwesoMuxConfig
import Foundation
import Testing
@testable import awesoMux

extension AgentPluginTemplateRendererTests {
    enum BundleIdentifierFallbackCase: String, CaseIterable {
        case bakesInstallingBundleIdentifier
        case unsafeBundleIdentifierFallsBack
    }

    @Test(arguments: BundleIdentifierFallbackCase.allCases)
    func bundleIdentifierFallback(_ scenario: BundleIdentifierFallbackCase) throws {
        switch scenario {
        case .bakesInstallingBundleIdentifier:
            try Self.withTemporaryDirectory { support in
                // A development/worktree install must recover to itself, so the
                // relocation lookup carries the installing bundle's id, not a fixed one.
                let command = try Self.bakedGrokCommand(
                    support: support,
                    bakedPath: "/abs/awesoMuxAgentHook",
                    bundleIdentifier: "com.interactivebuffoonery.awesomux.dev.0123456789ab"
                )
                #expect(command.contains("kMDItemCFBundleIdentifier == 'com.interactivebuffoonery.awesomux.dev.0123456789ab'"))
            }
        case .unsafeBundleIdentifierFallsBack:
            try Self.withTemporaryDirectory { support in
                let command = try Self.bakedGrokCommand(
                    support: support,
                    bakedPath: "/abs/awesoMuxAgentHook",
                    bundleIdentifier: "com.evil\"$(touch /tmp/awx-pwn)"
                )
                // The injection payload must never reach the baked shell command; the
                // query falls back to the known-safe production identifier.
                #expect(!command.contains("touch /tmp/awx-pwn"))
                #expect(command.contains("kMDItemCFBundleIdentifier == 'com.interactivebuffoonery.awesomux'"))
            }
        }
    }

    @Test("baked command honors the env override, then the baked path, at runtime")
    func bakedCommandResolvesOverrideThenBakedPath() throws {
        try Self.withTemporaryDirectory { work in
            let bakedURL = work.appending(path: "installed.app/Contents/MacOS/awesoMuxAgentHook")
            try Self.makeExecutableHook(at: bakedURL, marker: "BAKED")
            let overrideURL = work.appending(path: "override/awesoMuxAgentHook")
            try Self.makeExecutableHook(at: overrideURL, marker: "OVERRIDE")
            let command = try Self.bakedGrokCommand(support: work, bakedPath: bakedURL.path)

            // A: an explicit override that points at an executable wins.
            let overridden = try Self.runHook(command: command, in: work, envHook: overrideURL.path, mdfindLines: [])
            #expect(overridden.exitCode == 0)
            #expect(overridden.stdout == "OVERRIDE")

            // B: no override -> the render-time baked path runs.
            let baked = try Self.runHook(command: command, in: work, envHook: nil, mdfindLines: [])
            #expect(baked.exitCode == 0)
            #expect(baked.stdout == "BAKED")

            // A stale override (path no longer executable) must not be exec'd; the
            // `-x` guard falls through to the baked path instead of erroring.
            let staleOverride = work.appending(path: "gone/awesoMuxAgentHook").path
            let fallback = try Self.runHook(command: command, in: work, envHook: staleOverride, mdfindLines: [])
            #expect(fallback.exitCode == 0)
            #expect(fallback.stdout == "BAKED")
        }
    }

    @Test("baked command relocates a moved app via Spotlight, iterating candidates, else hints")
    func bakedCommandRelocatesViaSpotlightElseHints() throws {
        try Self.withTemporaryDirectory { work in
            // Baked path is gone (app moved away since install).
            let goneBaked = work.appending(path: "moved-away.app/Contents/MacOS/awesoMuxAgentHook").path
            let command = try Self.bakedGrokCommand(support: work, bakedPath: goneBaked)

            // First indexed candidate has no usable helper; a later one (name with
            // a space) does -> iteration must skip the dead entry and pick the live
            // one rather than stranding it behind a `head -1` pick.
            let deadApp = work.appending(path: "Stale.app")
            try FileManager.default.createDirectory(
                at: deadApp.appending(path: "Contents/MacOS"),
                withIntermediateDirectories: true
            )
            let liveApp = work.appending(path: "Relocated App.app")
            try Self.makeExecutableHook(at: liveApp.appending(path: "Contents/MacOS/awesoMuxAgentHook"), marker: "RELOCATED")

            let resolved = try Self.runHook(
                command: command,
                in: work,
                envHook: nil,
                mdfindLines: [deadApp.path, liveApp.path]
            )
            #expect(resolved.exitCode == 0)
            #expect(resolved.stdout == "RELOCATED")

            // Nothing indexed -> one hint on stderr, non-blocking exit 0, no helper run.
            let hinted = try Self.runHook(command: command, in: work, envHook: nil, mdfindLines: [])
            #expect(hinted.exitCode == 0)
            // A whole-stream emptiness check would be satisfied unconditionally
            // by a truncated capture, so it leans on the stderr assertion below:
            // that hint is written by the same `/bin/sh` child on the same run,
            // so a capture that lost stdout would have to have lost stderr too.
            // The ladder backgrounds nothing and the `mdfind` stub exits
            // immediately, leaving no grandchild holding the descriptors.
            #expect(hinted.stdout.isEmpty)
            #expect(hinted.stderr.contains("reinstall the awesoMux agent integration"))
        }
    }

    /// Renders the Grok tree with a chosen baked path / bundle id and returns the
    /// decoded first hook command — the exact string a provider runs through sh.
    static func bakedGrokCommand(
        support: URL,
        bakedPath: String,
        bundleIdentifier: String = "com.interactivebuffoonery.awesomux"
    ) throws -> String {
        let renderer = AgentPluginTemplateRenderer(
            resourcesDirectoryURL: packageResourcesURL,
            supportDirectoryURL: support,
            bundleIdentifier: bundleIdentifier
        )
        let rendered = try renderer.render(
            provider: .grok,
            setup: AgentIntegrationSetup(enabled: true),
            helperPath: AgentHookHelperPath(path: bakedPath, isDevelopmentBundle: false)
        )
        let hookURL = try #require(rendered.hookConfigURLs.first)
        let raw = try String(contentsOf: hookURL, encoding: .utf8)
        return try firstHookCommand(in: raw)
    }

    static func makeExecutableHook(at url: URL, marker: String) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "#!/bin/sh\nprintf '%s' '\(marker)'\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    struct HookRun {
        var stdout: String
        var stderr: String
        var exitCode: Int32
    }

    /// Runs the baked command under `/bin/sh` with `mdfind` stubbed via a
    /// prepended `PATH`. Stubbing is mandatory: a real awesoMux install would
    /// otherwise satisfy the Spotlight branch and mask the branch under test.
    /// Shell builtins cover the rest of the ladder, and `/usr/bin:/bin` stays on
    /// `PATH` for anything else.
    static func runHook(
        command: String,
        in workDir: URL,
        envHook: String?,
        mdfindLines: [String]
    ) throws -> HookRun {
        let stubDir = workDir.appending(path: "stub-bin-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stubDir, withIntermediateDirectories: true)
        let mdfindURL = stubDir.appending(path: "mdfind")
        let script: String
        if mdfindLines.isEmpty {
            script = "#!/bin/sh\n"
        } else {
            script = "#!/bin/sh\ncat <<'AWX_MDFIND_EOF'\n\(mdfindLines.joined(separator: "\n"))\nAWX_MDFIND_EOF\n"
        }
        try script.write(to: mdfindURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mdfindURL.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = workDir
        var environment = ["PATH": "\(stubDir.path):/usr/bin:/bin"]
        if let envHook {
            environment["AWESOMUX_AGENT_HOOK"] = envHook
        }
        process.environment = environment

        let captured = try captureOutput(of: process)
        return HookRun(
            stdout: captured.stdout,
            stderr: captured.stderr,
            exitCode: process.terminationStatus
        )
    }
}
