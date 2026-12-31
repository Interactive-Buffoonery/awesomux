import AwesoMuxTestSupport
import Foundation
import Testing

@Suite("Public seed source guard")
struct PublicSeedSourceScriptTests {
    enum LinearURLsCase: String, CaseIterable {
        case linearIssueLinksAreAllowed
        case rejectNonIssueLinearLinks = "nonIssueLinearWorkspaceLinksRemainRejected"
    }

    @Test(arguments: LinearURLsCase.allCases)
    func linearURLs(_ scenario: LinearURLsCase) throws {
        switch scenario {
        case .linearIssueLinksAreAllowed:
            let result = try runGuard(
                publicText: "https://linear.app/interactive-buffoonery/issue/INT-819/example"
            )

            #expect(result.status == 0)
            #expect(result.output.contains("check_public_seed_source: clean."))
        case .rejectNonIssueLinearLinks:
            let result = try runGuard(
                publicText: "https://linear.app/" + "interactive-buffoonery/project/private-plan"
            )

            #expect(result.status == 1)
            #expect(result.error.contains("non-issue Linear workspace URL"))
        }
    }

    private static let privateMarkers: [String] = [
        "contact@" + "interactivebuffoonery.app",
        "awesomux-" + "private",
        "awesomux-" + "internal",
        "COCKPIT" + "_TOKEN",
        "script/" + "cockpit/run.sh",
        "/Users/" + "sarah/project",
        "serabi" + "@example.com",
        "purple-" + "imac",
        "Jiggy" + "Brain",
    ]

    @Test(
        "private repository and maintainer markers remain rejected",
        arguments: privateMarkers)
    func privateMarkersRemainRejected(marker: String) throws {
        let result = try runGuard(publicText: marker)

        #expect(result.status == 1)
        #expect(result.error.contains("remains in the public seed surface"))
    }

    enum IgnoredFilesCase: String, CaseIterable {
        case trackedIgnoredFilesRemainScanned
        case untrackedIgnoredFilesAreNotScanned
    }

    @Test(arguments: IgnoredFilesCase.allCases)
    func ignoredFiles(_ scenario: IgnoredFilesCase) throws {
        switch scenario {
        case .trackedIgnoredFilesRemainScanned:
            let result = try runGuard(
                publicText: "public",
                // Split to avoid triggering the guard's own scan of this file.
                trackedIgnoredText: "/Users/" + "sarah/project"
            )

            #expect(result.status == 1)
            #expect(result.error.contains("real maintainer fixture path or host"))
        case .untrackedIgnoredFilesAreNotScanned:
            let result = try runGuard(
                publicText: "public",
                ignoredUntrackedText: "/Users/" + "sarah/project"
            )

            #expect(result.status == 0)
            #expect(result.output.contains("check_public_seed_source: clean."))
        }
    }

    @Test(
        "ordinary and PCRE2 matches report only filenames for source and binary files",
        arguments: ["/Users/" + "sarah/project", "https://linear.app/" + "interactive-buffoonery/project/private-plan"],
        [false, true])
    func matchesReportOnlyFilenames(marker: String, binary: Bool) throws {
        let contents = "private-payload-before " + marker + " private-payload-after"
        let result = try runGuard(publicText: binary ? "\0" + contents + "\0" : contents)

        #expect(result.status == 1)
        #expect(result.output == "PUBLIC.md\n")
        #expect(!result.error.contains(marker))
        #expect(!result.error.contains("private-payload"))
        #expect(!result.error.contains("\0"))
    }

    @Test("ripgrep execution errors fail the guard")
    func ripgrepExecutionErrorsFailTheGuard() throws {
        let result = try runGuard(publicText: "public", failingRipgrep: true)

        #expect(result.status == 1)
        #expect(result.error.contains("public seed source scan failed for pattern:"))
        #expect(result.error.contains("public seed source scan failed for PCRE2 pattern:"))
        #expect(result.error.contains("simulated rg failure"))
    }

    /// The purged directories are rejected on *existence*, not on content.
    /// Only a third of the files removed in the 2026-07-27 purge matched the
    /// string patterns above, so a content-only scan would have readmitted the
    /// rest unnoticed. The fixture content here is deliberately innocuous: if
    /// this test can only fail when the file contains a flagged string, it is
    /// testing the wrong thing.
    @Test(arguments: ["docs/plans", "docs/superpowers"], [false, true])
    func purgedPathsRemainRejected(directory: String, symlink: Bool) throws {
        let result = try runGuard(
            publicText: "public", purgedDirectory: directory,
            purgedFileText: "nothing sensitive in here at all",
            purgedPathKind: symlink ? .danglingSymlink : .directory
        )
        #expect(result.status == 1)
        #expect(result.error.contains(directory))
        #expect(result.error.contains("must not be reintroduced"))
    }

    /// `[[ -e ]]` alone is false for a dangling symlink, so a tracked
    /// `docs/superpowers -> nowhere` link would reintroduce the path while
    /// passing an existence check. The guard pairs `-e` with `-L` for that
    /// reason; this pins it.

    private enum PurgedPathKind {
        case directory
        case danglingSymlink
    }

    private func runGuard(
        publicText: String,
        failingRipgrep: Bool = false,
        ignoredUntrackedText: String? = nil,
        trackedIgnoredText: String? = nil,
        ignoredDistText: String? = nil,
        repetitions: Int = 1,
        purgedDirectory: String? = nil,
        purgedFileText: String = "",
        purgedPathKind: PurgedPathKind = .directory
    ) throws -> ShellResult {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "awesomux-public-seed-guard-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }

        let scriptDirectory = root.appending(path: "script", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scriptDirectory, withIntermediateDirectories: true)
        let sourceScript = try packageRootURL()
            .appending(path: "script/check_public_seed_source.sh")
        let copiedScript = scriptDirectory.appending(path: "check_public_seed_source.sh")
        try Data(contentsOf: sourceScript).write(to: copiedScript)
        try Data(publicText.utf8).write(to: root.appending(path: "PUBLIC.md"))
        try runGit(["init"], at: root)

        try prepareIgnoredFiles(
            in: root, ignoredUntrackedText: ignoredUntrackedText, trackedIgnoredText: trackedIgnoredText, ignoredDistText: ignoredDistText)

        try preparePurgedPath(in: root, directory: purgedDirectory, text: purgedFileText, kind: purgedPathKind)

        var environment = ProcessInfo.processInfo.environment
        if failingRipgrep {
            let binDirectory = root.appending(path: "bin", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)
            let ripgrep = binDirectory.appending(path: "rg")
            try Data("#!/bin/sh\necho 'simulated rg failure' >&2\nexit 2\n".utf8).write(to: ripgrep)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: ripgrep.path
            )
            environment["PATH"] = "\(binDirectory.path):\(environment["PATH"] ?? "")"
        }
        var status: Int32 = 0
        var output = ""
        var error = ""
        for _ in 0..<repetitions {
            let run = Process()
            run.executableURL = URL(fileURLWithPath: "/bin/bash")
            run.arguments = [copiedScript.path]
            run.environment = environment
            let captured = try captureOutput(of: run)
            status = max(status, run.terminationStatus)
            output += captured.stdout
            error += captured.stderr
        }
        return ShellResult(status: status, output: output, error: error)
    }

    private func prepareIgnoredFiles(in root: URL, ignoredUntrackedText: String?, trackedIgnoredText: String?, ignoredDistText: String?)
        throws
    {
        if ignoredUntrackedText != nil || trackedIgnoredText != nil {
            try Data("secret-dir/\n".utf8).write(to: root.appending(path: ".gitignore"))
            let ignoredDirectory = root.appending(path: "secret-dir", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: ignoredDirectory,
                withIntermediateDirectories: true
            )
            let ignoredText = try #require(ignoredUntrackedText ?? trackedIgnoredText)
            try Data(ignoredText.utf8).write(to: ignoredDirectory.appending(path: "leak.md"))
            if trackedIgnoredText != nil {
                // Keep the fixture faithful to the tracked-but-ignored scenario.
                try runGit(["add", "-f", ".gitignore", "secret-dir/leak.md"], at: root)
            }
        }

        if let ignoredDistText {
            try Data("dist/\n".utf8).write(to: root.appending(path: ".gitignore"))
            let bundleDirectory = root.appending(path: "dist/awesoMux.app/Contents/MacOS", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: bundleDirectory, withIntermediateDirectories: true)
            try Data(ignoredDistText.utf8).write(to: bundleDirectory.appending(path: "awesoMux"))
        }
    }

    private func preparePurgedPath(
        in root: URL, directory purgedDirectory: String?, text purgedFileText: String, kind purgedPathKind: PurgedPathKind
    ) throws {
        if let purgedDirectory {
            let path = root.appending(path: purgedDirectory, directoryHint: .isDirectory)
            switch purgedPathKind {
            case .directory:
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
                try Data(purgedFileText.utf8).write(to: path.appending(path: "resurrected.md"))
            case .danglingSymlink:
                try FileManager.default.createDirectory(
                    at: path.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try FileManager.default.createSymbolicLink(
                    atPath: path.path,
                    withDestinationPath: root.appending(path: "no-such-target").path
                )
            }
        }
    }

    private func runGit(_ arguments: [String], at root: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = root
        try process.run()
        try process.waitUntilExitEventually()
        try #require(process.terminationStatus == 0)
    }

    private struct ShellResult {
        let status: Int32
        let output: String
        let error: String
    }
}
