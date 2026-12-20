import Foundation
import UnicodeHygiene

// Hunk header and side numbering adapted from T3 Code at
// 63a921e0910fa596c77eafb7a0aa2ad357a26ffd, apps/server/src/pullRequest/
// pullRequestReviewGuideNormalize.ts and pullRequestReviewPosition.ts.
// Copyright (c) 2026 T3 Tools Inc. MIT license in THIRD_PARTY_NOTICES.md.

public struct UnifiedPatch: Equatable, Sendable {
    public enum Side: Hashable, Sendable {
        case old
        case new
    }

    public struct Location: Hashable, Sendable {
        public let path: String
        public let side: Side
        public let line: Int

        public init(path: String, side: Side, line: Int) {
            self.path = path
            self.side = side
            self.line = line
        }
    }

    public struct Row: Equatable, Identifiable, Sendable {
        public enum Kind: Equatable, Sendable {
            case context
            case addition
            case deletion
            case noNewline
        }

        // The patch-wide source line distinguishes repeated or malformed hunks.
        public let id: Int
        public let kind: Kind
        public let text: String
        public let oldLine: Int?
        public let newLine: Int?
    }

    public struct Hunk: Equatable, Identifiable, Sendable {
        public let id: Int
        public let heading: String
        public fileprivate(set) var rows: [Row] = []
        public fileprivate(set) var isComplete = false
    }

    public struct File: Equatable, Identifiable, Sendable {
        public struct DuplicateSection: Hashable, Sendable {
            fileprivate let endpoints: FileEndpoints
            fileprivate let occurrence: Int
        }

        public let id: Int
        public fileprivate(set) var duplicateSection: DuplicateSection?
        public fileprivate(set) var oldPath: String?
        public fileprivate(set) var newPath: String?
        public fileprivate(set) var metadata: [String] = []
        public fileprivate(set) var hunks: [Hunk] = []
        public fileprivate(set) var isBinary = false
        public fileprivate(set) var addedCount = 0
        public fileprivate(set) var deletedCount = 0
        public fileprivate(set) var largestLineNumber = 0
        public fileprivate(set) var hasInlinePatch = true

        public var path: String? { newPath ?? oldPath }
        public var displayPath: String? { path.map { UnifiedPatch.displayText($0) } }
        public var previousDisplayPath: String? {
            guard let oldPath, let newPath, !oldPath.utf8.elementsEqual(newPath.utf8) else { return nil }
            return UnifiedPatch.displayText(oldPath)
        }

        public func location(for row: Row, on side: Side) -> Location? {
            guard let path = side == .old ? oldPath : newPath,
                let line = side == .old ? row.oldLine : row.newLine,
                line > 0, !path.contains("\u{FFFD}")
            else { return nil }
            return Location(path: path, side: side, line: line)
        }

        public func row(at location: Location) -> Row? {
            let path = location.side == .old ? oldPath : newPath
            guard let path, path.utf8.elementsEqual(location.path.utf8), location.line > 0 else { return nil }
            for hunk in hunks where hunk.isComplete {
                if let row = hunk.rows.first(where: {
                    (location.side == .old ? $0.oldLine : $0.newLine) == location.line
                }) {
                    return row
                }
            }
            return nil
        }
    }

    public struct ProviderFile: Sendable {
        public enum Status: Equatable, Sendable {
            case added
            case modified
            case deleted
        }

        let path: String
        let previousPath: String?
        let patch: String?
        let status: Status

        public init(path: String, previousPath: String? = nil, patch: String? = nil, status: Status = .modified) {
            self.path = path
            self.previousPath = previousPath
            self.patch = patch
            self.status = status
        }
    }

    public let files: [File]
    public let isTruncated: Bool

    /// `filePath` and `previousPath` supply the missing file headers of a
    /// provider's per-file patch. A full Git patch supplies headers itself.
    public init(data: Data, isTruncated: Bool = false, filePath: String? = nil, previousPath: String? = nil) {
        var parser = Parser(filePath: filePath, previousPath: previousPath)
        for (index, line) in Self.lines(in: String(decoding: data, as: UTF8.self), cut: isTruncated).enumerated() {
            parser.consume(line[...], index: index + 1)
        }
        parser.finishFile()
        files = Self.distinguishDuplicateSections(parser.files)
        self.isTruncated = isTruncated
    }

    public init(providerFiles: [ProviderFile], isTruncated: Bool) {
        var index = 0
        var files: [File] = []
        for input in providerFiles {
            index += 1
            let oldPath = input.status == .added ? nil : (input.previousPath ?? input.path)
            let newPath = input.status == .deleted ? nil : input.path
            var parser = Parser(filePath: nil, previousPath: nil)
            parser.file = File(id: index, oldPath: oldPath, newPath: newPath, hasInlinePatch: input.patch != nil)
            if let text = input.patch {
                for line in Self.lines(in: text, cut: false) {
                    index += 1
                    // The provider supplies file identity separately. Never let a
                    // patch body replace it, even when a malformed body contains headers.
                    if line.hasPrefix("@@") || parser.hunk != nil {
                        guard !line.hasPrefix("diff --git ") else {
                            parser.invalidHunk = true
                            break
                        }
                        parser.consume(line[...], index: index)
                    }
                }
            }
            parser.finishFile()
            files.append(contentsOf: parser.files)
        }
        self.files = Self.distinguishDuplicateSections(files)
        self.isTruncated = isTruncated
    }

    fileprivate struct FileEndpoints: Hashable, Sendable {
        let old: Data?
        let new: Data?
    }

    private static func distinguishDuplicateSections(_ files: [File]) -> [File] {
        var counts: [Data: Int] = [:]
        for file in files {
            if let path = file.path { counts[Data(path.utf8), default: 0] += 1 }
        }
        var occurrences: [FileEndpoints: Int] = [:]
        return files.map { file in
            guard let path = file.path, counts[Data(path.utf8), default: 0] > 1 else { return file }
            let endpoints = FileEndpoints(
                old: file.oldPath.map { Data($0.utf8) }, new: file.newPath.map { Data($0.utf8) }
            )
            let occurrence = occurrences[endpoints, default: 0]
            occurrences[endpoints] = occurrence + 1
            var distinct = file
            distinct.duplicateSection = File.DuplicateSection(endpoints: endpoints, occurrence: occurrence)
            return distinct
        }
    }

    private static func lines(in text: String, cut: Bool) -> [String] {
        // Split on LF scalar, since Swift treats CRLF as one Character.
        let lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
        let count = lines.last?.isEmpty == true || cut ? max(0, lines.count - 1) : lines.count
        return lines.prefix(count).map { scalars in
            var line = ""
            line.unicodeScalars.append(contentsOf: scalars.last == "\r" ? scalars.dropLast() : scalars[...])
            return line
        }
    }

    package static func displayText(
        _ text: some StringProtocol,
        preservingTabs: Bool = false,
        preservingLineBreaks: Bool = false
    ) -> String {
        var rendered = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 9 where preservingTabs:
                rendered.append("\t")
            case 10 where preservingLineBreaks:
                rendered.append("\n")
            case 13 where preservingLineBreaks:
                continue
            case 0...31, 127...159, 0x2028, 0x2029:
                rendered += String(format: "<U+%04X>", scalar.value)
            default:
                if UnicodeHygiene.isUnsafePathScalar(scalar) {
                    rendered += String(format: "<U+%04X>", scalar.value)
                } else {
                    rendered.unicodeScalars.append(scalar)
                }
            }
        }
        return rendered
    }
}

private extension UnifiedPatch {
    struct Parser {
        private let hunkHeader = /^@@ -([0-9]+)(?:,([0-9]+))? \+([0-9]+)(?:,([0-9]+))? @@/
        var files: [File] = []
        var file: File
        var hunk: Hunk?
        var oldLine = 0
        var newLine = 0
        var remainingOld = 0
        var remainingNew = 0
        var invalidHunk = false
        var ignoringMalformedSection = false

        init(filePath: String?, previousPath: String?) {
            file = File(id: 0, oldPath: previousPath ?? filePath, newPath: filePath)
        }

        mutating func consume(_ line: Substring, index: Int) {
            if line.hasPrefix("diff --git ") {
                finishFile()
                let path = gitHeaderPath(line.dropFirst("diff --git ".count))
                file = File(id: index, oldPath: path, newPath: path)
                ignoringMalformedSection = false
                return
            }
            if file.isBinary || ignoringMalformedSection { return }
            if line.hasPrefix("@@") {
                finishHunk()
                if let match = line.prefixMatch(of: hunkHeader),
                    let old = Int(match.output.1), let new = Int(match.output.3),
                    let oldCount = Int(match.output.2 ?? "1"), let newCount = Int(match.output.4 ?? "1"),
                    old <= Int.max - oldCount, new <= Int.max - newCount,
                    old > 0 || oldCount == 0, new > 0 || newCount == 0
                {
                    oldLine = old
                    newLine = new
                    remainingOld = oldCount
                    remainingNew = newCount
                    invalidHunk = false
                    hunk = Hunk(id: index, heading: displayText(line))
                } else {
                    // Header-looking text after a malformed hunk can be a patch row.
                    hunk = Hunk(id: index, heading: displayText(line))
                    invalidHunk = true
                    ignoringMalformedSection = true
                }
                return
            }
            if hunk != nil {
                consumeRow(line, index: index)
                return
            }
            consumeHeader(line)
        }

        mutating func consumeHeader(_ line: Substring) {
            if line.hasPrefix("--- ") {
                file.oldPath = prefixedPath(line.dropFirst(4), prefix: "a/")
            } else if line.hasPrefix("+++ ") {
                file.newPath = prefixedPath(line.dropFirst(4), prefix: "b/")
            } else if line.hasPrefix("rename from ") || line.hasPrefix("copy from ") {
                file.oldPath = decodePath(line.dropFirst(line.hasPrefix("rename") ? 12 : 10))
            } else if line.hasPrefix("rename to ") || line.hasPrefix("copy to ") {
                file.newPath = decodePath(line.dropFirst(line.hasPrefix("rename") ? 10 : 8))
            } else if line.hasPrefix("new file mode ") {
                file.oldPath = nil
            } else if line.hasPrefix("deleted file mode ") {
                file.newPath = nil
            } else if line.hasPrefix("Binary files ") || line == "GIT binary patch" {
                file.isBinary = true
            } else if !line.isEmpty, !line.hasPrefix("index "), !line.hasPrefix("similarity index "),
                !line.hasPrefix("dissimilarity index ")
            {
                file.metadata.append(displayText(line))
            }
        }

        mutating func consumeRow(_ line: Substring, index: Int) {
            let kind: Row.Kind
            let text: Substring
            let old: Int?
            let new: Int?
            switch line.first {
            case "+" where remainingNew > 0:
                kind = .addition
                text = line.dropFirst()
                old = nil
                new = newLine
            case "-" where remainingOld > 0:
                kind = .deletion
                text = line.dropFirst()
                old = oldLine
                new = nil
            case " " where remainingOld > 0 && remainingNew > 0:
                kind = .context
                text = line.dropFirst()
                old = oldLine
                new = newLine
            case "\\" where line == "\\ No newline at end of file":
                kind = .noNewline
                text = ""
                old = nil
                new = nil
            default:
                invalidHunk = true
                return
            }
            if kind == .addition { file.addedCount += 1 }
            if kind == .deletion { file.deletedCount += 1 }
            file.largestLineNumber = max(file.largestLineNumber, old ?? 0, new ?? 0)
            if old != nil {
                remainingOld -= 1
                oldLine += 1
            }
            if new != nil {
                remainingNew -= 1
                newLine += 1
            }
            hunk?.rows.append(
                Row(
                    id: index, kind: kind, text: displayText(text, preservingTabs: true), oldLine: old, newLine: new
                ))
        }

        mutating func finishHunk() {
            guard var hunk else { return }
            hunk.isComplete = !invalidHunk && remainingOld == 0 && remainingNew == 0
            file.hunks.append(hunk)
            self.hunk = nil
        }

        mutating func finishFile() {
            finishHunk()
            if file.path != nil || !file.hunks.isEmpty || !file.metadata.isEmpty || file.isBinary {
                files.append(file)
            }
        }

        private func prefixedPath(_ field: Substring, prefix: String) -> String? {
            let token = field.prefix(while: { $0 != "\t" })
            let path = decodePath(token)
            guard path.hasPrefix(prefix) else { return nil }
            return String(path.dropFirst(prefix.count))
        }

        private func gitHeaderPath(_ field: Substring) -> String? {
            if field.hasPrefix("\"") {
                // A quote preceded by an odd run of backslashes is part of the name.
                var escaped = false
                for index in field.indices.dropFirst() {
                    if field[index] == "\"", !escaped {
                        let second = field[field.index(after: index)...].drop(while: { $0 == " " })
                        return prefixedPath(second, prefix: "b/")
                    }
                    escaped = field[index] == "\\" && !escaped
                }
                return nil
            }
            if let boundary = field.range(of: " \"b/") {
                return prefixedPath(field[field.index(after: boundary.lowerBound)...], prefix: "b/")
            }
            // Unquoted paths may contain spaces and even the string " b/".
            // For mode-only and binary changes, both path spellings are equal.
            let bytes = field.utf8
            guard bytes.count >= 5, (bytes.count - 5).isMultiple(of: 2) else { return nil }
            let path = String(decoding: bytes.dropFirst(2).prefix((bytes.count - 5) / 2), as: UTF8.self)
            return field.utf8.elementsEqual("a/\(path) b/\(path)".utf8) ? path : nil
        }

        private func decodePath(_ token: Substring) -> String {
            guard token.hasPrefix("\""), token.hasSuffix("\""), token.count >= 2 else { return String(token) }
            let bytes = token.utf8.dropFirst().dropLast()
            var decoded: [UInt8] = []
            var index = bytes.startIndex
            while index < bytes.endIndex {
                let byte = bytes[index]
                bytes.formIndex(after: &index)
                guard byte == 92, index < bytes.endIndex else {
                    decoded.append(byte)
                    continue
                }
                let escaped = bytes[index]
                bytes.formIndex(after: &index)
                switch escaped {
                case 48...55:
                    var value = UInt16(escaped - 48)
                    for _ in 0..<2 {
                        guard index < bytes.endIndex, (48...55).contains(bytes[index]) else { break }
                        value = value * 8 + UInt16(bytes[index] - 48)
                        bytes.formIndex(after: &index)
                    }
                    decoded.append(UInt8(truncatingIfNeeded: value))
                case 97: decoded.append(7)
                case 98: decoded.append(8)
                case 116: decoded.append(9)
                case 110: decoded.append(10)
                case 118: decoded.append(11)
                case 102: decoded.append(12)
                case 114: decoded.append(13)
                default: decoded.append(escaped)
                }
            }
            return String(decoding: decoded, as: UTF8.self)
        }
    }
}
