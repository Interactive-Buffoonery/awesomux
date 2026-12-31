import AwesoMuxCore
import Foundation

struct PathInfo {
    let project: String
    let displayPath: String
    let branch: String?
    let revealURL: URL?
    let copyPath: String
    let repoRootPath: String?
    let validatedRepoRootPath: String?
    let gitBranch: String?
    let gitHeadURL: URL?

    /// No-I/O preview: pure string derivation of project + display path.
    init(previewing rawWorkingDirectory: String, homeDirectory: URL) {
        // Trim only newlines (OSC 7 transport artifacts) — never spaces, which
        // can be legitimate trailing bytes in a directory name.
        let raw = rawWorkingDirectory.trimmingCharacters(in: .newlines)
        let expanded = Self.expandHome(raw.isEmpty ? "~" : raw, homeDirectory: homeDirectory)
        // Pure path normalization only — `standardizedFileURL` resolves
        // `.`/`..`/trailing slashes without touching disk; symlink resolution
        // (which stats) is deliberately left to the async `make` path.
        let directoryURL = URL(fileURLWithPath: expanded).standardizedFileURL

        if directoryURL.path == "/" {
            project = "/"
            displayPath = ""
        } else {
            let collapsed = Self.collapseHome(directoryURL.path, homeDirectory: homeDirectory)
            project = Self.displayString(directoryURL.lastPathComponent).nilIfEmpty ?? "workspace"
            displayPath = Self.displayString(collapsed)
        }
        branch = nil
        revealURL = nil
        copyPath = directoryURL.path
        repoRootPath = nil
        validatedRepoRootPath = nil
        gitBranch = nil
        gitHeadURL = nil
    }

    init(
        workingDirectory rawWorkingDirectory: String,
        fallbackProject: String,
        fileManager: FileManager,
        homeDirectory: URL
    ) {
        let home = homeDirectory.resolvingSymlinksInPath().standardizedFileURL
        let effectiveURL = Self.effectiveDirectory(rawWorkingDirectory, home: home, fileManager: fileManager)
        let repoRootURL = Self.repoRootURL(startingAt: effectiveURL, fileManager: fileManager)

        let rawProject: String
        let rawDisplayPath: String
        if let repoRootURL {
            let relativePath = Self.relativePath(from: repoRootURL, to: effectiveURL)
            rawProject = repoRootURL.lastPathComponent
            rawDisplayPath = relativePath.isEmpty ? "repo root" : relativePath
            repoRootPath = repoRootURL.path
            // Only a `.git` that passes the admin-dir validation is trusted enough
            // to run git subprocesses against. `repoRootPath` is set for any `.git`
            // marker (it drives the display path), but `validatedRepoRootPath` —
            // which scopes the gh/git lookups — is set only when the gitdir resolved,
            // so we never invoke git on an attacker-shaped `.git`. It stays non-nil
            // for a detached-but-valid repo (where `gitBranch` is nil).
            let gitDirectoryURL = Self.resolvedGitDirectoryURL(
                repoRootURL: repoRootURL,
                fileManager: fileManager
            )
            validatedRepoRootPath = gitDirectoryURL == nil ? nil : repoRootURL.path
            gitHeadURL = gitDirectoryURL?.appendingPathComponent("HEAD")
            let head =
                gitDirectoryURL
                .map { Self.headInfo(gitDirectoryURL: $0, fileManager: fileManager) }
            branch = head?.display
            gitBranch = head?.lookup
        } else if effectiveURL.path == "/" {
            rawProject = "/"
            rawDisplayPath = ""
            branch = nil
            repoRootPath = nil
            validatedRepoRootPath = nil
            gitBranch = nil
            gitHeadURL = nil
        } else {
            rawProject = effectiveURL.lastPathComponent
            rawDisplayPath = Self.collapseHome(effectiveURL.path, homeDirectory: home)
            branch = nil
            repoRootPath = nil
            validatedRepoRootPath = nil
            gitBranch = nil
            gitHeadURL = nil
        }

        project =
            Self.displayString(rawProject).nilIfEmpty
            ?? Self.displayString(fallbackProject).nilIfEmpty
            ?? "workspace"
        displayPath = Self.displayString(rawDisplayPath)
        revealURL = effectiveURL
        copyPath = effectiveURL.path
    }

    private static func effectiveDirectory(_ rawWorkingDirectory: String, home: URL, fileManager: FileManager) -> URL {
        // Layering: the *raw* working directory drives every filesystem
        // operation, copy, and reveal. Sanitization for display happens only on
        // the strings that get shown/spoken — sanitizing before `fileExists`
        // would corrupt valid paths (a real `bad\tpath` dir would be statted as
        // `bad path`) and make Copy Path hand back something that won't `cd`.
        // Trim only newlines (OSC 7 transport artifacts) — never spaces, which
        // can be legitimate trailing bytes in a directory name (the path would
        // otherwise be statted, copied, and revealed with the name truncated).
        let raw = rawWorkingDirectory.trimmingCharacters(in: .newlines)
        let expandedPath = Self.expandHome(
            raw.isEmpty ? "~" : raw,
            homeDirectory: home
        )
        let directoryURL = URL(fileURLWithPath: expandedPath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        // The first ancestor that actually exists. When the cwd was deleted out
        // from under a shell, this backs off to a live directory so the label,
        // tooltip, Copy Path, and Reveal all agree on one real folder.
        return
            Self.existingDirectoryURL(
                startingAt: directoryURL,
                fileManager: fileManager
            ) ?? directoryURL
    }

    // MARK: - Display sanitization

    /// Strips C0/DEL control bytes (to spaces) for anything rendered or spoken.
    /// Applied only to display strings — never to a path used for I/O.
    private static func displayString(_ value: String) -> String {
        TerminalAccessibilityPathFormatter.sanitizedForSpeech(value)
    }

    // MARK: - Home expansion / collapse

    private static func expandHome(_ path: String, homeDirectory: URL) -> String {
        guard path == "~" || path.hasPrefix("~/") else {
            return path
        }

        let suffix = path.dropFirst()
        return homeDirectory.path + suffix
    }

    private static func collapseHome(_ path: String, homeDirectory: URL) -> String {
        let homePath = homeDirectory.standardizedFileURL.path
        guard path == homePath || path.hasPrefix(homePath + "/") else {
            return path
        }

        let suffix = String(path.dropFirst(homePath.count))
        return suffix.isEmpty ? "~" : "~" + suffix
    }
}

extension PathInfo {

    // MARK: - Branch parsing

    /// Reads `.git/HEAD` once and derives both the chip's display string and the
    /// raw local branch name used for the PR lookup. `lookup` is non-nil only for
    /// a real `refs/heads/<name>` branch — a remote ref, detached HEAD, or
    /// unreadable HEAD has no branch to ask `gh pr view` about, so the PR chip is
    /// skipped while the branch chip may still show a shortened label / short SHA.
    private static func headInfo(
        gitDirectoryURL: URL,
        fileManager: FileManager
    ) -> (display: String?, lookup: String?) {
        let headURL = gitDirectoryURL.appendingPathComponent("HEAD")
        guard let line = readBoundedFirstLine(headURL, fileManager: fileManager) else {
            return (nil, nil)
        }

        let head = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let refPrefix = "ref:"
        if head.hasPrefix(refPrefix) {
            let ref =
                head
                .dropFirst(refPrefix.count)
                .trimmingCharacters(in: .whitespaces)
            let branchPrefix = "refs/heads/"
            if ref.hasPrefix(branchPrefix) {
                let name = String(ref.dropFirst(branchPrefix.count))
                return (sanitizedBranch(name), name.isEmpty ? nil : name)
            }

            // Non-branch symbolic ref (e.g. refs/remotes/origin/main): show the
            // last meaningful component(s) rather than leaking the raw ref path
            // behind a branch icon. No local branch → no PR lookup.
            let components = ref.split(separator: "/").map(String.init)
            if ref.hasPrefix("refs/remotes/"), components.count >= 2 {
                return (sanitizedBranch(components.suffix(2).joined(separator: "/")), nil)
            }
            if let last = components.last {
                return (sanitizedBranch(last), nil)
            }
            return (sanitizedBranch(ref), nil)
        }

        // Detached HEAD is a raw object id. Only render it as a short SHA when it
        // actually is ASCII hex — a non-hex / truncated HEAD (mid-rebase,
        // tooling) gets no chip rather than `@ <garbage>`. The ASCII guard
        // matters: `isHexDigit` alone also admits fullwidth Unicode hex glyphs
        // (U+FF10…), which a hostile HEAD could use to render an odd chip.
        guard head.count >= 7, head.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return (nil, nil)
        }
        return ("@ " + String(head.prefix(7)), nil)
    }

    /// Strips control bytes and bidi override/embedding/isolate format
    /// characters from a branch label, then caps its length. The branch comes
    /// from another repo's `.git/HEAD` (a clone, a dependency, an agent's
    /// checkout) and is rendered into the chip, tooltip, VoiceOver, and the
    /// clipboard — a U+202E override could otherwise visually spoof the chip.
    /// Bidi *marks* (LRM/RLM) are kept, matching the path-sanitizer house
    /// decision; only the spoofing-capable overrides are removed.
    private static func sanitizedBranch(_ raw: String) -> String? {
        let speechSafe = TerminalAccessibilityPathFormatter.sanitizedForSpeech(raw)
        let filtered = speechSafe.unicodeScalars.filter { !BranchNameSanitizer.isBidiOverrideScalar($0) }
        let result = String(String.UnicodeScalarView(filtered))
            .trimmingCharacters(in: .whitespaces)
        guard !result.isEmpty else {
            return nil
        }
        return String(result.prefix(120))
    }

    // MARK: - Bounded file reads

    /// Reads at most `maxBytes` of the first line of a regular file. Git's
    /// `HEAD`, `.git` pointer, and `gitdir` backlink are all tiny single-line
    /// files; a hostile repo could otherwise point us at a multi-gigabyte file
    /// or a FIFO and hang/OOM the resolver. Symlinks and non-regular files are
    /// rejected outright.
    static func readBoundedFirstLine(
        _ url: URL,
        fileManager: FileManager,
        maxBytes: Int = 4096
    ) -> String? {
        // `attributesOfItem` follows symlinks (it reports the *target's* type), so
        // check the link itself first — otherwise a `HEAD` symlink pointing at an
        // arbitrary regular file would pass the type guard below.
        guard
            let isSymbolicLink = try? url.resourceValues(
                forKeys: [.isSymbolicLinkKey]
            ).isSymbolicLink, !isSymbolicLink
        else {
            return nil
        }
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
            (attributes[.type] as? FileAttributeType) == .typeRegular
        else {
            return nil
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes),
            let contents = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        // Take everything up to the first line break. `prefix(while:)` (unlike
        // `split`, which omits empty subsequences) preserves a leading blank line
        // as an empty first line, so a HEAD that starts with `\n` reads as "" and
        // fails ref/SHA parsing rather than silently using the second line.
        return String(contents.prefix { $0 != "\n" && $0 != "\r" })
    }

    // MARK: - Relative path

    private static func relativePath(from root: URL, to directory: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let directoryPath = directory.standardizedFileURL.path

        guard directoryPath != rootPath,
            directoryPath.hasPrefix(rootPath + "/")
        else {
            return ""
        }

        return String(directoryPath.dropFirst(rootPath.count + 1))
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

/// Shared Trojan-Source scalar detection between the chip's display
/// sanitizer (`PathInfo.sanitizedBranch`, which STRIPS these
/// scalars and still shows a chip) and the branch-list menu
/// (`BranchListMenuModel.otherBranches`, which EXCLUDES the whole row
/// instead — a raw `for-each-ref` name is executed via `git checkout`, so
/// display-sanitizing it while acting on the unsanitized bytes would be
/// worse than not listing it).
enum BranchNameSanitizer {
    /// True for bidi override/embedding/isolate format characters (LRE/RLE/
    /// PDF/LRO/RLO, LRI/RLI/FSI/PDI) — the scalars Trojan-Source spoofing
    /// relies on. Bidi *marks* (LRM/RLM) are intentionally excluded.
    static func isBidiOverrideScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x202A...0x202E,  // LRE RLE PDF LRO RLO
            0x2066...0x2069:  // LRI RLI FSI PDI
            true
        default:
            false
        }
    }

    /// True if `name` carries a C0 control byte/DEL or a bidi override scalar.
    static func containsSpoofableScalars(_ name: String) -> Bool {
        name.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F || isBidiOverrideScalar(scalar)
        }
    }
}
