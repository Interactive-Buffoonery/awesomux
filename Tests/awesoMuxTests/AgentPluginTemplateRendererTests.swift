import AwesoMuxTestSupport
import AwesoMuxConfig
import Foundation
import Testing
@testable import awesoMux

@Suite("Agent plugin template renderer")
struct AgentPluginTemplateRendererTests {
    enum ProviderTreesCase: String, CaseIterable {
        case rendersClaudeTreeWithBakedHelperPath
        case rendersCodexTreeWithBakedHelperPath
        case rendersGrokTreeWithBakedHelperPath
        case renderAntigravityWithBakedHelper = "rendersAntigravityTreeWithBakedHelperPath"
    }

    @Test(arguments: ProviderTreesCase.allCases)
    func providerTrees(_ scenario: ProviderTreesCase) throws {
        switch scenario {
        case .rendersClaudeTreeWithBakedHelperPath:
            try checkRendersClaudeTreeWithBakedHelperPath()
        case .rendersCodexTreeWithBakedHelperPath:
            try checkRendersCodexTreeWithBakedHelperPath()
        case .rendersGrokTreeWithBakedHelperPath:
            try checkRendersGrokTreeWithBakedHelperPath()
        case .renderAntigravityWithBakedHelper:
            try checkRenderAntigravityWithBakedHelper()
        }
    }

    private func checkRendersClaudeTreeWithBakedHelperPath() throws {
        try Self.withTemporaryDirectory { support in
            let renderer = Self.renderer(support: support)
            let helper = AgentHookHelperPath(
                path: "/Applications/awesoMux.app/Contents/MacOS/awesoMuxAgentHook", isDevelopmentBundle: false)

            let rendered = try renderer.render(
                provider: .claudeCode,
                setup: AgentIntegrationSetup(enabled: true, binaryPath: "/opt/homebrew/bin/claude"),
                helperPath: helper
            )

            #expect(rendered.provider == .claudeCode)
            #expect(rendered.helperPath == helper.path)
            #expect(FileManager.default.fileExists(atPath: rendered.marketplaceRootURL.path))
            // The marketplace catalog the CLI installs from must be present at the root.
            let marketplaceURL = rendered.marketplaceRootURL
                .appending(path: ".claude-plugin/marketplace.json")
            #expect(FileManager.default.fileExists(atPath: marketplaceURL.path))

            let hookURL = try #require(rendered.hookConfigURLs.first)
            let hookContents = try String(contentsOf: hookURL, encoding: .utf8)
            // The bare default that relies on PATH must be gone; the baked path
            // is now the second rung of a runtime resolution ladder, env
            // override intact.
            #expect(!hookContents.contains(AgentPluginTemplateRenderer.helperPlaceholderToken))
            let command = try Self.firstHookCommand(in: hookContents)
            Self.expectResolutionLadder(command, bakedPath: helper.path)
            #expect(command.contains("\"$AWESOMUX_AGENT_HOOK\" --provider claude-code"))
        }
    }

    private func checkRendersCodexTreeWithBakedHelperPath() throws {
        try Self.withTemporaryDirectory { support in
            let renderer = Self.renderer(support: support)
            let helper = AgentHookHelperPath(
                path: "/Applications/awesoMux.app/Contents/MacOS/awesoMuxAgentHook", isDevelopmentBundle: false)

            let rendered = try renderer.render(
                provider: .codex,
                setup: AgentIntegrationSetup(enabled: true, configHome: "/Users/example/.codex"),
                helperPath: helper
            )

            let pluginManifest = rendered.marketplaceRootURL
                .appending(path: "plugins/awesomux-codex-status/.codex-plugin/plugin.json")
            #expect(FileManager.default.fileExists(atPath: pluginManifest.path))

            let hookURL = try #require(rendered.hookConfigURLs.first)
            let hookContents = try String(contentsOf: hookURL, encoding: .utf8)
            let command = try Self.firstHookCommand(in: hookContents)
            Self.expectResolutionLadder(command, bakedPath: helper.path)
            #expect(command.contains("\"$AWESOMUX_AGENT_HOOK\" --provider codex"))
        }
    }

    private func checkRendersGrokTreeWithBakedHelperPath() throws {
        try Self.withTemporaryDirectory { support in
            let renderer = Self.renderer(support: support)
            let helper = AgentHookHelperPath(
                path: "/Applications/awesoMux.app/Contents/MacOS/awesoMuxAgentHook", isDevelopmentBundle: false)

            let rendered = try renderer.render(
                provider: .grok,
                setup: AgentIntegrationSetup(enabled: true, configHome: "/Users/example/.grok"),
                helperPath: helper
            )

            let marketplaceManifest = rendered.marketplaceRootURL
                .appending(path: ".grok-plugin/marketplace.json")
            let pluginManifest = rendered.marketplaceRootURL
                .appending(path: "plugins/awesomux-grok-status/.grok-plugin/plugin.json")
            #expect(FileManager.default.fileExists(atPath: marketplaceManifest.path))
            #expect(FileManager.default.fileExists(atPath: pluginManifest.path))

            let hookURL = try #require(rendered.hookConfigURLs.first)
            let hookContents = try String(contentsOf: hookURL, encoding: .utf8)
            let command = try Self.firstHookCommand(in: hookContents)
            Self.expectResolutionLadder(command, bakedPath: helper.path)
            #expect(command.contains("\"$AWESOMUX_AGENT_HOOK\" --provider grok"))
        }
    }

    private func checkRenderAntigravityWithBakedHelper() throws {
        try Self.withTemporaryDirectory { support in
            let renderer = Self.renderer(support: support)
            let helper = AgentHookHelperPath(
                path: "/Applications/awesoMux.app/Contents/MacOS/awesoMuxAgentHook",
                isDevelopmentBundle: false
            )

            let rendered = try renderer.render(
                provider: .antigravity,
                setup: AgentIntegrationSetup(enabled: true, configHome: "/Users/example/.gemini"),
                helperPath: helper
            )

            let marketplaceManifest = rendered.marketplaceRootURL
                .appending(path: ".claude-plugin/marketplace.json")
            let pluginManifest = rendered.marketplaceRootURL
                .appending(path: "plugins/awesomux-antigravity-status/plugin.json")
            #expect(FileManager.default.fileExists(atPath: marketplaceManifest.path))
            #expect(FileManager.default.fileExists(atPath: pluginManifest.path))

            let hookURL = try #require(rendered.hookConfigURLs.first)
            let hookContents = try String(contentsOf: hookURL, encoding: .utf8)
            let command = try Self.firstHookCommand(in: hookContents)
            Self.expectResolutionLadder(command, bakedPath: helper.path)
            #expect(command.contains("\"$AWESOMUX_AGENT_HOOK\" --provider antigravity --event "))
        }
    }

    @Test("a hostile baked helper path executes literally through the rendered hook")
    func renderingEscapesHelperPath() throws {
        try Self.withTemporaryDirectory { support in
            let helper = support.appending(path: "Applications/Awesome's $(bad) App.app/Contents/MacOS/awesoMuxAgentHook")
            try Self.makeExecutableHook(at: helper, marker: "HOSTILE-PATH")
            let command = try Self.bakedGrokCommand(support: support, bakedPath: helper.path)
            let result = try Self.runHook(command: command, in: support, envHook: nil, mdfindLines: [])
            #expect(result.exitCode == 0)
            #expect(result.stdout == "HOSTILE-PATH")
            #expect(result.stderr.isEmpty)
        }
    }

    @Test("re-rendering replaces a stale tree rather than merging into it")
    func reRenderReplacesStaleTree() throws {
        try Self.withTemporaryDirectory { support in
            let renderer = Self.renderer(support: support)
            let first = AgentHookHelperPath(path: "/first/awesoMuxAgentHook", isDevelopmentBundle: false)
            let second = AgentHookHelperPath(path: "/second/awesoMuxAgentHook", isDevelopmentBundle: false)
            let setup = AgentIntegrationSetup(enabled: true)

            _ = try renderer.render(provider: .claudeCode, setup: setup, helperPath: first)
            let rendered = try renderer.render(provider: .claudeCode, setup: setup, helperPath: second)

            let hookURL = try #require(rendered.hookConfigURLs.first)
            let hookContents = try String(contentsOf: hookURL, encoding: .utf8)
            #expect(hookContents.contains(second.path))
            #expect(!hookContents.contains(first.path))
        }
    }

    @Test("rendered files and tree root get private permissions")
    func renderedArtifactsArePrivate() throws {
        try Self.withTemporaryDirectory { support in
            let renderer = Self.renderer(support: support)
            let rendered = try renderer.render(
                provider: .claudeCode,
                setup: AgentIntegrationSetup(enabled: true),
                helperPath: AgentHookHelperPath(path: "/abs/awesoMuxAgentHook", isDevelopmentBundle: false)
            )

            #expect(try Self.permissions(at: rendered.marketplaceRootURL) == 0o700)
            let hookURL = try #require(rendered.hookConfigURLs.first)
            #expect(try Self.permissions(at: hookURL) == 0o600)
        }
    }

    @Test("render fails and removes its copied tree when private permissions cannot be set")
    func renderFailsWhenCopiedTreeCannotBeMadePrivate() throws {
        try Self.withTemporaryDirectory { support in
            let target =
                support
                .appending(path: "AgentIntegrations/rendered/claude_code", directoryHint: .isDirectory)
            let renderer = AgentPluginTemplateRenderer(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: support,
                fileManager: RendererPermissionFailingFileManager(path: target.path)
            )

            #expect {
                try renderer.render(
                    provider: .claudeCode,
                    setup: AgentIntegrationSetup(enabled: true),
                    helperPath: AgentHookHelperPath(
                        path: "/abs/awesoMuxAgentHook",
                        isDevelopmentBundle: false
                    )
                )
            } throws: { error in
                guard case let AgentPluginTemplateRendererError.directoryPermissionsUpdateFailed(url, _) = error else { return false }
                return url == target
            }
            #expect(!FileManager.default.fileExists(atPath: target.path))
        }
    }

    static func renderer(support: URL) -> AgentPluginTemplateRenderer {
        AgentPluginTemplateRenderer(
            resourcesDirectoryURL: packageResourcesURL,
            supportDirectoryURL: support
        )
    }

    static func withTemporaryDirectory(_ operation: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "awesomux-agent-plugin-renderer-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try operation(directory)
    }

    private static func permissions(at url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let rawPermissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        return rawPermissions & 0o777
    }

    static func firstHookCommand(in raw: String) throws -> String {
        let data = Data(raw.utf8)
        if let decoded = try? JSONDecoder().decode(HooksManifest.self, from: data),
            let entry = decoded.hooks.values.first?.first,
            let command = entry.hooks.first?.command
        {
            return command
        }
        let antigravity = try JSONDecoder().decode(
            [String: [String: [AntigravityHookEntry]]].self,
            from: data
        )
        let eventEntries = try #require(antigravity.values.first?.values.first)
        let firstEntry = try #require(eventEntries.first)
        return try #require(firstEntry.command ?? firstEntry.hooks?.first?.command)
    }

    private struct HookCommand: Decodable {
        let command: String
    }

    private struct AntigravityHookEntry: Decodable {
        let command: String?
        let hooks: [HookCommand]?
    }

    private struct HookEntry: Decodable {
        let hooks: [HookCommand]
    }

    private struct HooksManifest: Decodable {
        let hooks: [String: [HookEntry]]
    }

    /// Asserts the baked command carries the full runtime resolution ladder:
    /// an env override guarded by `-x`, the baked path as the second rung, and a
    /// Spotlight bundle-id fallback that iterates candidates rather than trusting
    /// the first index hit.
    static func expectResolutionLadder(_ command: String, bakedPath: String) {
        let quoted = "'\(bakedPath.replacingOccurrences(of: "'", with: "'\\''"))'"
        #expect(command.contains("[ -n \"$AWESOMUX_AGENT_HOOK\" ] && [ -x \"$AWESOMUX_AGENT_HOOK\" ]"))
        #expect(command.contains("elif [ -x \(quoted) ]; then AWESOMUX_AGENT_HOOK=\(quoted);"))
        #expect(command.contains("mdfind \"kMDItemCFBundleIdentifier == '"))
        #expect(command.contains("while IFS= read -r app;"))
        #expect(command.contains("exit 0"))
    }

}

private final class RendererPermissionFailingFileManager: FileManager {
    let path: String

    init(path: String) {
        self.path = path
        super.init()
    }

    override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        if path == self.path {
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.setAttributes(attributes, ofItemAtPath: path)
    }
}
