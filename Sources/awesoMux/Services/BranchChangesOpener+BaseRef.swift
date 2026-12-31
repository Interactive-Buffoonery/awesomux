import UnicodeHygiene
import AwesoMuxCore
import Foundation
import SecureFileIO

extension BranchChangesOpener {
    // MARK: Base resolution

    /// One bounded `for-each-ref` listing, then a client-side ladder.
    ///
    /// Client-side rather than `git symbolic-ref refs/remotes/origin/HEAD`
    /// followed by fallbacks, because that is four more subprocesses on the
    /// common path and this needs one. Output line ORDER is never relied on —
    /// `for-each-ref` sorts by refname, so `origin/HEAD` arrives before
    /// `origin/main` today and nothing in the format promises it will tomorrow.
    func resolveBaseRef(inDirectory directory: URL) async -> Result<String, BranchChangesFailure> {
        let result = await runner.run(
            arguments: ["--no-optional-locks", "for-each-ref", "--format=%(refname)%09%(symref)"]
                + Self.refPatterns,
            inDirectory: directory
        )
        let data: Data
        // A truncated listing is still usable, symref step included: every row
        // that arrived whole names a ref that exists, and `selectBaseRef`
        // already demands the symref's *target* row be present before trusting
        // it. A retained prefix holding both rows answers the question for
        // itself, so a listing-wide veto would only discard the repository's
        // own answer over refs that were never in doubt.
        var wasTruncated = false
        switch result {
        case .success(let output):
            data = output
        case .outputTruncated(let output):
            data = output
            wasTruncated = true
        case .executableNotFound:
            return .failure(.gitUnavailable)
        case .nonZeroExit, .spawnFailure, .timedOut, .outputNotDrained:
            return .failure(.baseResolutionFailed)
        }

        let rows = Self.parseRefRows(data, dropsLastLine: wasTruncated)
        guard let base = Self.selectBaseRef(rows: rows) else {
            // What a truncated listing did NOT contain is not evidence of
            // absence: the rows past the cap were never read. "This repository
            // has no default branch" asserts something about refs awesoMux
            // never saw, so an unmatched truncated listing is reported as the
            // failed lookup it is.
            return .failure(wasTruncated ? .baseResolutionFailed : .noDefaultBranch)
        }
        return .success(base)
    }

    /// `refname` → symref target (empty when the ref is not symbolic).
    ///
    /// - Parameter dropsLastLine: Whether the final line may be a fragment
    ///   because the output hit its cap. Only *may*: a cap that landed exactly
    ///   on a newline cut between rows rather than through one, so the final
    ///   line is whole and dropping it would discard a rung the ladder could
    ///   have used. The trailing newline is the evidence, and it is the one the
    ///   common case has — `for-each-ref` terminates every row.
    static func parseRefRows(_ data: Data, dropsLastLine: Bool) -> [String: String] {
        let text = UnicodeHygiene.repairedUTF8(data)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        if dropsLastLine, !text.hasSuffix("\n"), !lines.isEmpty {
            lines.removeLast()
        }
        var rows: [String: String] = [:]
        for line in lines {
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = fields.first, !name.isEmpty else { continue }
            rows[String(name)] = fields.count > 1 ? String(fields[1]) : ""
        }
        return rows
    }

    /// The first ladder rung that names a ref actually present in `rows`.
    static func selectBaseRef(rows: [String: String]) -> String? {
        if let target = rows[originHeadRef] {
            // Accepted only if it points inside `origin`, is not `origin/HEAD`
            // itself, and names a ref this same listing saw. The prefix check
            // is what stops a hostile checkout's `refs/remotes/origin/HEAD`
            // from handing git an argument of its choosing; the leading-dash
            // guard is the second fence for the same attack.
            if target.hasPrefix(originPrefix), target != originHeadRef,
                !target.hasPrefix("-"), rows[target] != nil
            {
                return target
            }
        }
        return baseRefLadder.first { rows[$0] != nil }
    }

    // MARK: Commands

    /// Diff options come AFTER the subcommand. Git exits 129 ("usage") when a
    /// diff-only option is passed before `diff`, so the order here is load
    /// bearing rather than stylistic.
    ///
    /// `--merge-base` compares the merge base of `baseRef` and HEAD with the
    /// *working tree*, so uncommitted work on the branch is included and
    /// untracked files are not — which is what the document's header says.
    /// `-c diff.external=` and `--no-ext-diff` / `--no-textconv` keep a repo's
    /// configured helpers from being spawned once per changed file inside a
    /// ten-second budget. `core.fsmonitor=false` keeps a configured watchman
    /// from being started by this read.
    static func diffArguments(
        baseRef: String,
        comparison: BranchChangesComparison = .branchAndEdits
    ) -> [String] {
        let arguments = [
            "--no-optional-locks",
            "-c", "core.fsmonitor=false",
            "-c", "diff.external=",
            "-c", "diff.suppressBlankEmpty=false",
            "diff",
            "--no-ext-diff",
            "--no-textconv",
            "--submodule=short",
            "--no-color",
            "--patch",
            "--src-prefix=a/",
            "--dst-prefix=b/",
            "--output-indicator-new=+",
            "--output-indicator-old=-",
            "--output-indicator-context= ",
        ]
        return arguments + (comparison == .branchAndEdits ? ["--merge-base", baseRef, "--"] : ["HEAD", "--"])
    }

    // MARK: Cache slot

    /// The slot key: the validated root, the raw branch, and the base ref,
    /// length-prefixed so the boundary between fields cannot be shifted.
    ///
    /// Stable across renders on purpose. `PaneLayoutReducer.openDocumentTab`
    /// dedupes by normalized URL and `DocumentFileWatcher` re-arms across the
    /// atomic rename, so running the command again refreshes the open tab in
    /// place instead of stacking a second one beside it.
    static func cacheIdentityKey(
        validatedRepoRootPath: String,
        gitBranch: String?,
        baseRef: String
    ) -> String {
        GeneratedDocumentCache.cacheIdentityKey(
            domain: "branch-changes",
            fields: [validatedRepoRootPath, gitBranch ?? detachedSlotMarker, baseRef]
        )
    }

    // MARK: Localized errors

    static func failureDescription(for failure: BranchChangesFailure) -> String {
        switch failure {
        case .remotePane, .noRepository, .unvalidatedRepository, .noDefaultBranch, .gitUnavailable, .baseResolutionFailed:
            return repositoryMessage(failure)
        case .diffFailed(let exitCode):
            return String(
                localized: "Git couldn't produce the diff. It exited with status \(exitCode).",
                comment: "Branch diff failure naming the exit status git returned"
            )
        case .diffInvocationFailed:
            return String(
                localized: "Git couldn't produce the diff because the command didn't finish correctly. Try again.",
                comment: "Branch diff failure when the git subprocess could not start or drain its output"
            )
        case .diffTimedOut:
            return String(
                localized:
                    "Git took too long to produce the diff and awesoMux stopped waiting. Try again, or run git diff in the terminal.",
                comment: "Branch diff failure when the git subprocess hit its deadline"
            )
        case .diffTooLarge:
            return String(
                localized:
                    "This branch's diff is larger than awesoMux can render. Compare a narrower range in the terminal instead.",
                comment: "Branch diff failure when the diff exceeded both the size cap and the deadline"
            )
        case .repositoryChanged, .automaticComparisonChanged:
            return changeMessage(repositoryChanged: failure == .repositoryChanged)
        case .cacheWriteFailed:
            return String(
                localized: "awesoMux couldn't save the rendered diff to its cache.",
                comment: "Branch diff failure when writing the rendered Markdown to the app cache fails"
            )
        case .paneClosed:
            return String(
                localized: "The pane closed while awesoMux was preparing the changes.",
                comment: "Branch diff failure when the originating pane went away mid-render"
            )
        case .superseded:
            // Present so the enum stays exhaustively described, not because a
            // user sees it: the caller returns silently on this case, because a
            // newer run of the same command is still on its way to the screen.
            return String(
                localized: "A newer run of Show Branch Changes replaced this one.",
                comment: "Branch diff outcome when a newer invocation superseded this one"
            )
        }
    }
    private static func changeMessage(repositoryChanged: Bool) -> String {
        if repositoryChanged {
            return String(
                localized:
                    "The repository changed while awesoMux was reading it, so the diff wouldn't have matched the branch it names. Try again.",
                comment: "Branch diff failure when HEAD moved between the start and end of the read"
            )
        }
        return String(
            localized: "The terminal’s comparison changed. Use Refresh to open its current branch or comparison.",
            comment: "Local Changes status when the current terminal no longer matches this cached comparison"
        )
    }
    private static func repositoryMessage(_ failure: BranchChangesFailure) -> String {
        switch failure {
        case .remotePane: return remotePaneMessage
        case .noRepository: return noRepositoryMessage
        case .unvalidatedRepository: return unvalidatedRepositoryMessage
        case .noDefaultBranch: return noDefaultBranchMessage
        case .gitUnavailable: return gitUnavailableMessage
        default: return baseResolutionFailedMessage
        }
    }
    private static var remotePaneMessage: String {
        return String(
            localized:
                "Branch changes need a local checkout. To review a published pull request over SSH, choose Pane → Open Pull Request and paste its URL.",
            comment: "Branch diff failure when the pane runs over SSH"
        )
    }
    private static var noRepositoryMessage: String {
        return String(
            localized:
                "This pane's working directory isn't inside a git repository, so there is no branch to compare.",
            comment: "Branch diff failure when the pane's directory is not in a repository"
        )
    }
    private static var unvalidatedRepositoryMessage: String {
        return String(
            localized:
                "awesoMux found a .git here but wouldn't run git against it — it may be a symlink, or point somewhere outside the repository.",
            comment:
                "Branch diff failure when the repository's .git failed admin-directory validation"
        )
    }
    private static var noDefaultBranchMessage: String {
        return String(
            localized:
                "awesoMux couldn't find a branch to compare against. It looks for origin's default branch, then main or master — a repository with no remote, no commits, or differently named branches has none of them.",
            comment:
                "Branch diff failure when no default base branch could be resolved, including the no-remote and empty-repository cases"
        )
    }
    private static var gitUnavailableMessage: String {
        return String(
            localized:
                "awesoMux couldn't find git. Install the Xcode command line tools, or git through Homebrew, and try again.",
            comment: "Branch diff failure when no git executable was found"
        )
    }
    private static var baseResolutionFailedMessage: String {
        return String(
            localized:
                "awesoMux couldn't read this repository's branches. Git didn't finish the lookup.",
            comment:
                "Branch diff failure when the ref listing could not be run or did not complete"
        )
    }
}
