import AwesoMuxConfig
import AwesoMuxCore
import CryptoKit
import Foundation
import SecureFileIO

extension RemoteMarkdownSnapshotFetcher {
    func fetchOutput(for reference: RemoteMarkdownReference) async -> BoundedCommandResult {
        if let fetchOverride {
            return await fetchOverride(reference)
        }
        // The full result, not `completeData`: only `.success` is the file, but
        // the other cases are what tell the failure document whether this was an
        // oversize file or a connection problem. The runner's cap is
        // maxFileSizeBytes + 1 so an oversize remote surfaces as truncation
        // rather than a silently short body.
        return await runner.runDetailed(
            arguments: Self.sshArguments(target: reference.sshTarget, path: reference.remotePath, transport: transport),
            inDirectory: FileManager.default.currentDirectoryPath
        )
    }

    static func sshArguments(
        target: String,
        path: String,
        transport: RemoteMarkdownTransport = .managed
    ) -> [String] {
        let multiplexing = transport == .managed ? AmxBackend.sshMultiplexingOptions() : []
        return multiplexing + [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=5",
            "-o", "NumberOfPasswordPrompts=0",
            "--",
            target,
            remoteReadCommand(path: path),
        ]
    }

    static func remoteReadCommand(path: String) -> String {
        let quotedPath = Self.shellSingleQuoted(path)
        let missing = RemoteReadExit.fileNotReadable
        let tooLarge = RemoteReadExit.fileTooLarge
        // zsh expands an unescaped tilde in parameter-removal patterns.
        return
            "p=\(quotedPath); case \"$p\" in \"~/\"*) p=\"$HOME/${p#\\~/}\";; esac; [ -f \"$p\" ] || exit \(missing); size=$(wc -c < \"$p\") || exit \(missing); [ \"$size\" -le \(DocumentURLValidator.maxFileSizeBytes) ] || exit \(tooLarge); cat -- \"$p\""
    }

    func write(
        _ content: Data,
        at fileURL: URL,
        for reference: RemoteMarkdownReference
    ) -> RemoteMarkdownSnapshot? {
        do {
            guard validatedCacheDirectory(createIfMissing: true) != nil else { return nil }
            try fileManager.writeOwnerOnlyFile(at: fileURL, contents: content)
            return RemoteMarkdownSnapshot(fileURL: fileURL, identity: reference.identity)
        } catch {
            return nil
        }
    }

    func cachedSnapshot(for reference: RemoteMarkdownReference) -> RemoteMarkdownSnapshot? {
        guard validatedCacheDirectory(createIfMissing: false) != nil else { return nil }
        let fileURL = cacheFileURL(for: reference)
        guard ((try? fileURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile) == true else {
            return nil
        }
        guard !Self.isLegacyFailurePage(at: fileURL) else {
            try? fileManager.removeItem(at: fileURL)
            return nil
        }
        return RemoteMarkdownSnapshot(fileURL: fileURL, identity: reference.identity)
    }

    /// Avoid another SSH round trip for an immediate restart after a successful
    /// cache write. Future timestamps are not evidence of freshness.
    func isFreshSnapshot(
        at fileURL: URL,
        for identity: ResourceIdentity,
        now: Date = Date()
    ) -> Bool {
        guard let reference = RemoteMarkdownReference.make(identity: identity),
            fileURL.standardizedFileURL == cacheFileURL(for: reference).standardizedFileURL,
            (try? fileManager.destinationOfSymbolicLink(atPath: fileURL.path)) == nil,
            fileManager.isReadableFile(atPath: fileURL.path),
            validatedCacheDirectory(createIfMissing: false) != nil,
            let modified = (try? fileManager.attributesOfItem(atPath: fileURL.path))?[.modificationDate] as? Date
        else {
            return false
        }
        let age = now.timeIntervalSince(modified)
        guard age >= 0 && age < 60,
            let contents = try? SecureFileReader.read(
                at: fileURL,
                maximumBytes: DocumentURLValidator.maxFileSizeBytes,
                symlinkPolicy: .rejectFinalComponent
            )
        else { return false }
        return !contents.data.starts(with: Self.legacyFailurePreamble)
            && String(data: contents.data, encoding: .utf8) != nil
    }

    /// Builds shipped before the failure page moved to its own name wrote that
    /// page to the snapshot path, where this cache lookup would keep serving it
    /// back — labelled as a point-in-time copy of the user's file — forever.
    /// The new hash orphans most of those entries by renaming the slot, but the
    /// invariant is "app-authored copy is never a snapshot", so it is enforced
    /// here rather than left to that side effect. Sniffing the app-authored
    /// preamble is the only available signal; a real document that opens with
    /// those exact two lines is merely re-fetched.
    private static let legacyFailurePreamble = Data("# Couldn't fetch remote Markdown\n\nawesoMux could not read ".utf8)

    private static func isLegacyFailurePage(at fileURL: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: legacyFailurePreamble.count)) == legacyFailurePreamble
    }

    func validatedCacheDirectory(createIfMissing: Bool) -> URL? {
        fileManager.validatedOwnerOnlyDirectory(
            at: cacheDirectoryURL,
            createIfMissing: createIfMissing
        )
    }

    func cacheFileURL(for reference: RemoteMarkdownReference) -> URL {
        cacheDirectoryURL.appending(path: cacheFileName(for: reference))
    }

    func cacheFileName(for reference: RemoteMarkdownReference) -> String {
        let ext = (reference.remotePath as NSString).pathExtension.lowercased()
        return "\(Self.stableHash(Self.cacheIdentityKey(reference.identity))).\(ext)"
    }

    func failureFileURL(for reference: RemoteMarkdownReference) -> URL {
        cacheDirectoryURL.appending(path: failureFileName(for: reference))
    }

    func snapshotFileURLs(for identity: ResourceIdentity) -> Set<URL>? {
        guard let reference = RemoteMarkdownReference.make(identity: identity) else {
            return nil
        }
        return [cacheFileURL(for: reference), failureFileURL(for: reference)]
    }

    /// Deliberately not `cacheFileName`: an app-generated failure page written to
    /// the snapshot path would be found by `cachedSnapshot` on the next failed
    /// fetch and presented to the user as a point-in-time copy of their file.
    /// The extension is always `md` because the page is app-authored Markdown,
    /// whatever extension the remote file carried.
    private func failureFileName(for reference: RemoteMarkdownReference) -> String {
        "\(Self.stableHash(Self.cacheIdentityKey(reference.identity)))\(Self.failureDocumentSuffix)"
    }

    /// The suffix of the app-generated failure page filename. Exposed so the
    /// refresh path can tell "showing the failure page" from "showing a cached
    /// copy" without reproducing the cache hash.
    static let failureDocumentSuffix = ".failure.md"

    /// Whether `fileURL` names the app-generated failure page rather than a
    /// cached copy of the remote file. A remote file artificially named
    /// `x.failure.md` cannot collide: its cache name is `<hash>.md`.
    static func isFailureDocumentPath(_ fileURL: URL) -> Bool {
        fileURL.lastPathComponent.hasSuffix(failureDocumentSuffix)
    }

    func failureMarkdown(
        for reference: RemoteMarkdownReference,
        reason: RemoteMarkdownFailureReason
    ) -> String {
        // The code-span delimiters stay in Swift, outside the localized key.
        // `markdownInlineCode` seals an attacker-influenced origin by stripping
        // backticks and nothing else, which only holds while a balanced pair
        // surrounds it — a translation that dropped or unbalanced them would
        // un-seal the value, and `[`, `]`, `(`, `)` all survive
        // `UnicodeHygiene.containsUnsafePathScalars`, so a link could be
        // injected into a page the user is primed to trust.
        let origin = "`\(Self.markdownInlineCode(reference.origin))`"
        switch reason {
        case .oversize:
            // Shares the document pane's rejection key: same fact, same shape,
            // and the delimiter around the first argument is the caller's, not
            // the key's. A second translation unit would only let the two
            // statements of one cap drift.
            return """
                # \(String(localized: "Remote Markdown is too large", comment: "Heading of the generated page shown when a remote Markdown file exceeds the size cap"))

                \(String(localized: "Can't open \(origin): file exceeds the \(DocumentURLValidator.maxFileSizeMegabytes) MB size limit.", comment: "Document pane error; first placeholder is the quoted file name, second is the cap in whole megabytes"))
                """
        case .notFound:
            return """
                # \(String(localized: "Remote Markdown file not found", comment: "Heading of the generated page shown when a remote Markdown file is missing or unreadable"))

                \(String(localized: "awesoMux connected to the host but could not read \(origin).", comment: "Body of the missing remote Markdown page; the placeholder is the remote origin"))

                \(String(localized: "Check that the file still exists at that path and that your account can read it.", comment: "Remediation line of the missing remote Markdown page"))
                """
        case .connection:
            return """
                # \(String(localized: "Couldn't fetch remote Markdown", comment: "Heading of the generated page shown when a remote Markdown fetch fails"))

                \(String(localized: "awesoMux could not read \(origin) using SSH.", comment: "Body of the failed remote Markdown fetch page; the placeholder is the remote origin"))

                \(String(localized: "Check that the host is reachable and your SSH config can connect without an interactive password prompt.", comment: "Remediation line of the failed remote Markdown fetch page"))
                """
        }
    }

    static func shellSingleQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    // Strip backticks rather than backslash-escaping them: a backslash does NOT
    // escape a delimiter inside a CommonMark code span, so a backtick in `origin`
    // could otherwise close the span and inject Markdown into the app-generated
    // failure page. Origins are single-line (control scalars are rejected
    // upstream), so removal keeps them readable while sealing the span.
    static func markdownInlineCode(_ value: String) -> String {
        value.replacingOccurrences(of: "`", with: "")
    }

    private static func cacheIdentityKey(_ identity: ResourceIdentity) -> String {
        guard case .remote(let target) = identity.location else {
            preconditionFailure("Remote Markdown cache keys require a remote identity")
        }
        return ["remote", target.user, target.host, identity.path.rawValue]
            .map { "\($0.utf8.count):\($0)" }
            .joined(separator: "|")
    }

    /// Must be preimage-resistant, not merely well-distributed: the remote path
    /// reaches here from an OSC payload that any process in the SSH'd pane can
    /// emit. 64-bit FNV-1a is trivially invertible, so an attacker could solve
    /// for a path whose hash lands on a victim path's cache slot, have their
    /// content written there, and see it served back as "Read-only snapshot
    /// from <victim path>". 128 bits of SHA-256 is far past birthday reach for
    /// a per-user cache directory.
    private static func stableHash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .prefix(16)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
