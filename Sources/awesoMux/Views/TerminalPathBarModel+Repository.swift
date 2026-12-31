import AwesoMuxCore
import Foundation

extension PathInfo {

    // MARK: - Filesystem walks

    static func existingDirectoryURL(
        startingAt url: URL,
        fileManager: FileManager
    ) -> URL? {
        var candidate = url.standardizedFileURL

        while true {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory) {
                return isDirectory.boolValue ? candidate : candidate.deletingLastPathComponent()
            }

            let parent = candidate.deletingLastPathComponent()
            guard parent.path != candidate.path else {
                return nil
            }
            candidate = parent
        }
    }

    static func repoRootURL(
        startingAt url: URL,
        fileManager: FileManager
    ) -> URL? {
        GitRepoRootLocator.repoRootURL(startingAt: url, fileManager: fileManager)
    }

    // MARK: - Git directory resolution (validated)

    /// Resolves the git admin directory for a repo root, validating it before we
    /// ever read from it. `.git` may be a directory (normal repo) or a file
    /// containing `gitdir: <path>` (worktree / submodule). A hostile repo can
    /// point that `gitdir:` at any absolute or relative path, so the resolved
    /// target must look like a real git admin directory, and for worktrees its
    /// backlink must point back to the `.git` file we started from. Anything
    /// that fails validation yields `nil` (no branch chip) rather than a read
    /// from an attacker-chosen location.
    static func resolvedGitDirectoryURL(
        repoRootURL: URL,
        fileManager: FileManager
    ) -> URL? {
        let dotGitURL = repoRootURL.appendingPathComponent(".git")
        // A legitimate `.git` is a regular directory or a regular file, never a
        // symlink. Reject a symlinked `.git` outright — following it would let an
        // attacker-planted link redirect the whole validated-gitdir contract at an
        // arbitrary target (and then `git` itself would operate there).
        guard
            let isSymlink = try? dotGitURL.resourceValues(
                forKeys: [.isSymbolicLinkKey]
            ).isSymbolicLink, !isSymlink
        else {
            return nil
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: dotGitURL.path, isDirectory: &isDirectory) else {
            return nil
        }

        if isDirectory.boolValue {
            return isGitAdminDirectory(dotGitURL, fileManager: fileManager) ? dotGitURL : nil
        }

        guard let line = readBoundedFirstLine(dotGitURL, fileManager: fileManager) else {
            return nil
        }

        let marker = "gitdir:"
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(marker) else {
            return nil
        }

        let gitDirectoryPath =
            trimmed
            .dropFirst(marker.count)
            .trimmingCharacters(in: .whitespaces)
        guard !gitDirectoryPath.isEmpty else {
            return nil
        }

        let candidate: URL =
            gitDirectoryPath.hasPrefix("/")
            ? URL(fileURLWithPath: gitDirectoryPath)
            : repoRootURL.appendingPathComponent(gitDirectoryPath)
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL

        var targetIsDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: resolved.path, isDirectory: &targetIsDirectory),
            targetIsDirectory.boolValue,
            isGitAdminDirectory(resolved, fileManager: fileManager)
        else {
            return nil
        }

        // Worktree admin dirs carry a `commondir` and a `gitdir` backlink. When
        // present, require the backlink to resolve to the `.git` file we read —
        // this is the containment check that a redirected gitdir can't forge.
        guard
            !fileManager.fileExists(atPath: resolved.appendingPathComponent("commondir").path)
                || worktreeBacklinkMatches(adminDirectory: resolved, dotGitFileURL: dotGitURL, fileManager: fileManager)
        else { return nil }
        return resolved
    }

    /// A git admin directory has a regular-file `HEAD` plus either a `commondir`
    /// (worktree admin dir) or both `objects/` and `refs/` (full repo /
    /// submodule). A bare directory an attacker redirected us at — `~/.ssh`,
    /// say — has none of these, so it fails here and we never read its files.
    private static func isGitAdminDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        let headURL = url.appendingPathComponent("HEAD")
        var headIsDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: headURL.path, isDirectory: &headIsDirectory),
            !headIsDirectory.boolValue
        else {
            return false
        }

        if fileManager.fileExists(atPath: url.appendingPathComponent("commondir").path) {
            return true
        }

        var objectsIsDirectory: ObjCBool = false
        var refsIsDirectory: ObjCBool = false
        let hasObjects =
            fileManager.fileExists(
                atPath: url.appendingPathComponent("objects").path,
                isDirectory: &objectsIsDirectory
            ) && objectsIsDirectory.boolValue
        let hasRefs =
            fileManager.fileExists(
                atPath: url.appendingPathComponent("refs").path,
                isDirectory: &refsIsDirectory
            ) && refsIsDirectory.boolValue
        return hasObjects && hasRefs
    }

    private static func worktreeBacklinkMatches(
        adminDirectory: URL,
        dotGitFileURL: URL,
        fileManager: FileManager
    ) -> Bool {
        let backlinkURL = adminDirectory.appendingPathComponent("gitdir")
        guard let content = readBoundedFirstLine(backlinkURL, fileManager: fileManager) else {
            return false
        }

        let backlinkPath = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !backlinkPath.isEmpty else {
            return false
        }

        let backlinkURLResolved =
            (backlinkPath.hasPrefix("/")
            ? URL(fileURLWithPath: backlinkPath)
            : adminDirectory.appendingPathComponent(backlinkPath))
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let expected = dotGitFileURL.resolvingSymlinksInPath().standardizedFileURL
        return backlinkURLResolved.path == expected.path
    }
}
