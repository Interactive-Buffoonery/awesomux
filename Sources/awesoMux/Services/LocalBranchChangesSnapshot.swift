import AwesoMuxConfig
import AwesoMuxCore
import Darwin
import Foundation
import SecureFileIO

enum BranchChangesComparison: Equatable, Sendable {
    case branchAndEdits
    case workingTree

    var title: String {
        switch self {
        case .branchAndEdits: String(localized: "Branch + edits")
        case .workingTree: String(localized: "Working tree")
        }
    }
}

struct LocalBranchChangesSnapshot: Sendable {
    let patch: UnifiedPatch

    // The suffix remains stable for existing cache ownership and restore. A
    // private version marker distinguishes new UTF-8 payloads from old Markdown.
    private static let marker = "<!-- awesomux-native-branch-changes-v1:"
    private static let complete = marker + "complete -->\n"
    private static let cut = marker + "truncated -->\n"

    static func encode(diff: Data, isTruncated: Bool) -> String {
        (isTruncated ? cut : complete) + diff.base64EncodedString()
    }

    static func load(_ url: URL) -> ReadResult {
        let directory = url.deletingLastPathComponent()
        guard BranchChangesOpener().contains(url),
            url.lastPathComponent.hasSuffix(BranchChangesOpener.fileNameSuffix),
            FileManager.default.validatedOwnerOnlyDirectory(at: directory, createIfMissing: false) != nil,
            let canonicalDirectory = realpath(directory.path, nil)
        else { return .unavailable }
        defer { free(canonicalDirectory) }

        // Foundation can spell /private/var as /var. Compare the same canonical
        // filesystem paths as SecureFileReader, including byte-exact names.
        guard let handle = try? SecureFileReader.open(at: url, symlinkPolicy: .rejectFinalComponent),
            strcmp(handle.resolvedURL.deletingLastPathComponent().path, canonicalDirectory) == 0,
            handle.permissions & 0o777 == 0o600,
            let data = try? handle.read(maximumBytes: DocumentURLValidator.maxFileSizeBytes),
            let source = String(data: data, encoding: .utf8)
        else { return .unavailable }
        return read(source)
    }

    static func read(_ source: String) -> ReadResult {
        let prefix: String
        if source.hasPrefix(complete) {
            prefix = complete
        } else if source.hasPrefix(cut) {
            prefix = cut
        } else {
            return source.hasPrefix(marker) ? .unavailable : .legacy
        }
        guard let data = Data(base64Encoded: String(source.dropFirst(prefix.count))),
            data.count <= BranchChangesOpener.diffMaximumOutputBytes
        else { return .unavailable }
        return .native(
            LocalBranchChangesSnapshot(
                patch: UnifiedPatch(data: data, isTruncated: prefix == cut)
            ))
    }

    enum ReadResult: Sendable {
        case native(LocalBranchChangesSnapshot)
        case legacy
        case unavailable
    }
}
