import CryptoKit
import Foundation

/// Digests the **pre-bake** bundled plugin source for Claude / Codex / Grok so
/// status can tell when a newer awesoMux ships different hooks than the user
/// last installed.
///
/// The digest intentionally ignores the baked helper *path* (it changes when the
/// app moves or a `dist/` build is used), but it does fold in the render-format
/// *version* (`AgentPluginTemplateRenderer.renderFormatVersion`): the event names
/// and command skeleton are what actually break status when they drift, and the
/// command skeleton is produced by the renderer, not the bundled bytes. Folding
/// the version in means a change to how the command is rendered re-delivers to
/// existing installs even though the bundled `hooks.json` is byte-identical.
/// `AWESOMUX_AGENT_HOOK` still overrides the fallback at runtime either way.
enum AgentPluginSourceFingerprint {
    static let claudeDocumentSkillPath = "skills/awesomux-documents/SKILL.md"

    static let claudeMarketplacePath = ".claude-plugin/marketplace.json"

    static let snapshotVersion = "rendered-v1"

    /// Hash what an install should contain, independent of the next app's
    /// renderer. Never adopt the contents of a writable install as the baseline.
    static func renderedClaudeDigest(renderer: AgentPluginTemplateRenderer, helperPath: String) -> String? {
        let root = renderer.bundledTreeURL(provider: .claudeCode)
        return digest(paths: contentRelativePaths(for: .claudeCode) + [claudeMarketplacePath], renderFormatVersion: snapshotVersion) {
            path in
            let url = root.appending(path: path)
            if AgentPluginProvider.claudeCode.helperPathFileRelativePaths.contains(path) {
                return try? renderer.bakedHooks(at: url, helperPath: helperPath)
            }
            return try? Data(contentsOf: url)
        }
    }

    /// Process-lifetime cache: bundled plugin source is immutable for a running
    /// app (tests inject alternate resource roots via the cache key).
    /// Locked access; `nonisolated(unsafe)` satisfies Swift 6 global-mutable rules.
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var digestCache: [String: String] = [:]

    /// Stable hex digest of the provider's bundled content files, or `nil` when
    /// the tree is incomplete (tests / missing resources).
    static func digest(
        provider: AgentPluginProvider,
        resourcesDirectoryURL: URL,
        fileManager: FileManager = .default,
        renderFormatVersion: String = AgentPluginTemplateRenderer.renderFormatVersion
    ) -> String? {
        let cacheKey = "\(provider.rawValue)\u{1F}\(resourcesDirectoryURL.path)\u{1F}\(renderFormatVersion)"
        cacheLock.lock()
        if let cached = digestCache[cacheKey] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        guard
            let computed = computeDigest(
                provider: provider,
                resourcesDirectoryURL: resourcesDirectoryURL,
                fileManager: fileManager,
                renderFormatVersion: renderFormatVersion
            )
        else {
            return nil
        }

        cacheLock.lock()
        digestCache[cacheKey] = computed
        cacheLock.unlock()
        return computed
    }

    private static func computeDigest(
        provider: AgentPluginProvider,
        resourcesDirectoryURL: URL,
        fileManager: FileManager,
        renderFormatVersion: String
    ) -> String? {
        let root =
            resourcesDirectoryURL
            .appending(path: provider.bundledTreeRelativePath, directoryHint: .isDirectory)
        return digest(paths: contentRelativePaths(for: provider), renderFormatVersion: renderFormatVersion) { relativePath in
            let url = root.appending(path: relativePath)
            guard fileManager.fileExists(atPath: url.path) else { return nil }
            return try? Data(contentsOf: url)
        }
    }

    static func digest(
        paths: [String],
        renderFormatVersion: String = AgentPluginTemplateRenderer.renderFormatVersion,
        content: (String) -> Data?
    ) -> String? {
        var hasher = SHA256()
        // Fold in the render-format version so a change to the baked command
        // shape (bundled bytes unchanged) still shifts the digest and re-delivers
        // to existing installs. See AgentPluginTemplateRenderer.renderFormatVersion.
        hasher.update(data: Data("render-format\u{1F}\(renderFormatVersion)".utf8))
        hasher.update(data: Data([0]))
        var hashedAnyFile = false

        for relativePath in paths.sorted() {
            guard let data = content(relativePath) else { return nil }
            hashedAnyFile = true
            // Path prefix keeps two files with identical bodies from colliding.
            hasher.update(data: Data(relativePath.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: data)
            hasher.update(data: Data([0]))
        }

        guard hashedAnyFile else { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // Before receipts recorded rendered content, a status check could
    // replace files without refreshing the receipt. These are the four
    // shipped format-1 trees, hashed with digest(paths:) including the
    // marketplace. They qualify for confirmation only. New installs
    // carry their own snapshot and do not need entries here.
    static let earlierClaudeBundles: Set<String> = [
        "21dd120a09a2e231ad4a9ec9f3077d7c2c93282658261a61538309d0f07c5bc3",  // v0.8.0 to v0.20.0
        "acac496133bceb6df457293aadfbcb1d97ebe816ad3660deee14dc3a5e2439f7",  // v0.21.0 to v0.24.0
        "ae6b547087321a0a6c68c3c53f26cd55c177568138457ed272ee89e7b6035aa2",  // v0.25.0 to v0.28.2
        "3a1242155e1e9d13cf89539923207b225245f63d5e218cff2af7f2ff94580c50",  // v0.29.0 to v0.30.0
    ]

    static func claudePaths(pluginName: String, includesDocuments: Bool) -> [String] {
        let prefix = "plugins/\(pluginName)/"
        var paths = [prefix + "hooks/hooks.json", prefix + ".claude-plugin/plugin.json"]
        if includesDocuments { paths.append(prefix + claudeDocumentSkillPath) }
        return paths
    }

    /// Bundled files that define plugin behavior for a provider. Keep in sync
    /// with the trees under `Resources/AgentIntegrations/{claude_code,codex,grok}`.
    static func contentRelativePaths(for provider: AgentPluginProvider) -> [String] {
        switch provider {
        case .claudeCode:
            claudePaths(pluginName: "awesomux-runtime-status", includesDocuments: true)
        case .codex:
            [
                "plugins/awesomux-codex-status/hooks/hooks.json",
                "plugins/awesomux-codex-status/.codex-plugin/plugin.json",
            ]
        case .grok:
            [
                "plugins/awesomux-grok-status/hooks/hooks.json",
                "plugins/awesomux-grok-status/.grok-plugin/plugin.json",
            ]
        case .antigravity:
            [
                "plugins/awesomux-antigravity-status/hooks.json",
                "plugins/awesomux-antigravity-status/plugin.json",
            ]
        }
    }

    /// Shared Settings copy when the recorded install no longer matches the
    /// bundled source the running app would install.
    static let outdatedInstallGuidance = String(
        localized: "A newer awesoMux status plugin is available. Restart open sessions after updating.",
        comment: "Status plugin update available in Agents settings"
    )

    static let legacyInstallMissingDigestGuidance = String(
        localized: "Review this older installation before updating the status plugin.",
        comment: "An old plugin install record has no source fingerprint"
    )
}
