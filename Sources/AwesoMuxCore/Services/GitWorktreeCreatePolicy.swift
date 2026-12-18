import Foundation

public enum GitWorktreeCreateValidationIssue: Equatable, Sendable {
    case blankBranchName
    case invalidBranchName
    case targetPathMustBeAbsolute
    case parentDirectoryMissing
    case parentDirectoryNotWritable
    case targetAlreadyExists
    case targetOverlapsWorktree(URL)
}

public struct GitWorktreeCreatePolicy: Sendable {
    public init() {}

    public func candidateTargetPath(
        repositoryContext: GitRepositoryContext,
        branchName: String
    ) -> URL? {
        let component = sanitizedPathComponent(branchName)
        guard !component.isEmpty else { return nil }
        return targetContainerPath(repositoryContext: repositoryContext).appendingPathComponent(component, isDirectory: true)
    }

    /// The `.worktrees/` container before a branch name is available.
    /// Anchored to the main checkout so linked worktrees create flat siblings.
    public func targetContainerPath(repositoryContext: GitRepositoryContext) -> URL {
        mainRepositoryRoot(repositoryContext: repositoryContext).appendingPathComponent(".worktrees", isDirectory: true)
    }

    /// The repo's actual checkout root, resolved the same way regardless of
    /// which worktree you invoke from: a linked worktree's own `.git` is a
    /// FILE pointing back at `<main>/.git/worktrees/<name>`, so
    /// `--git-common-dir` always resolves to `<main>/.git` no matter where
    /// it's run — its parent is the one root every worktree of this repo
    /// agrees on. `invocationRoot`, by contrast, is `--show-toplevel`, which
    /// deliberately reports wherever you're STANDING, not the shared root.
    private func mainRepositoryRoot(repositoryContext: GitRepositoryContext) -> URL {
        repositoryContext.canonicalCommonGitDirectory.deletingLastPathComponent()
    }

    /// The create form's pre-fill, including when its container does not exist.
    public func formTargetPathPrefill(
        repositoryContext: GitRepositoryContext,
        branchName: String
    ) -> String {
        candidateTargetPath(repositoryContext: repositoryContext, branchName: branchName)?.path ?? ""
    }

    public func validate(
        _ request: GitWorktreeCreateRequest,
        currentWorktrees: [GitWorktreeRecord],
        fileManager: FileManager = .default
    ) -> [GitWorktreeCreateValidationIssue] {
        var issues: [GitWorktreeCreateValidationIssue] = []
        if request.mode.branchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(.blankBranchName)
        }
        guard request.targetPath.path.hasPrefix("/") else {
            issues.append(.targetPathMustBeAbsolute)
            return issues
        }
        let candidate = canonicalPathComponents(request.targetPath)
        let parent = request.targetPath.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        let parentIsRealDirectory = fileManager.fileExists(atPath: parent.path, isDirectory: &isDirectory) && isDirectory.boolValue
        if parentIsRealDirectory {
            if !fileManager.isWritableFile(atPath: parent.path) {
                issues.append(.parentDirectoryNotWritable)
            }
        } else if candidate.starts(with: canonicalPathComponents(targetContainerPath(repositoryContext: request.repositoryContext))) {
            // `git worktree add` creates missing intermediate directories under
            // `.worktrees/`; only the main checkout root needs to be writable.
            // Targets outside this convention still need an existing parent.
            if !fileManager.isWritableFile(atPath: mainRepositoryRoot(repositoryContext: request.repositoryContext).path) {
                issues.append(.parentDirectoryNotWritable)
            }
        } else {
            issues.append(.parentDirectoryMissing)
        }
        if fileManager.fileExists(atPath: request.targetPath.path) {
            issues.append(.targetAlreadyExists)
        }
        // Targets may nest under main or the invocation worktree, but not
        // another linked worktree. An existing worktree nested under the
        // target remains an overlap regardless of where this was invoked.
        let invocationRoot = canonicalPathComponents(request.repositoryContext.invocationRoot)
        for record in currentWorktrees where !record.isMainWorktree {
            let existing = canonicalPathComponents(record.canonicalPath)
            let isOwnInvocationRoot = existing == invocationRoot
            if !isOwnInvocationRoot, candidate.starts(with: existing) {
                issues.append(.targetOverlapsWorktree(record.canonicalPath))
                break
            }
            if existing.starts(with: candidate) {
                issues.append(.targetOverlapsWorktree(record.canonicalPath))
                break
            }
        }
        return issues
    }

    public func sanitizedPathComponent(_ branchName: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
        // Preserve trailing hyphens while the user types a branch name;
        // the live suggestion is recomputed on every keystroke.
        return branchName.unicodeScalars.map { invalid.contains($0) ? "-" : String($0) }
            .joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }
}

public func canonicalPathComponents(_ url: URL) -> [String] {
    url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
}
