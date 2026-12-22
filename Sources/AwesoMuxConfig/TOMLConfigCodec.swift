import Foundation
import os
import TOML

private let configLogger = Logger(
    subsystem: "com.interactivebuffoonery.awesomux",
    category: "settings.config"
)

public struct TOMLConfigCodec: Sendable {
    static let maxInputSize = 256 * 1024
    static let maxTableKeys = 128
    static var inputTooLargeError: ConfigLoadError {
        .invalidValue(path: "$", message: "Input exceeds maximum size of \(maxInputSize) bytes")
    }
    private static let ownedTerminalTableKeys: Set<String> = [
        "clipboard_write_policy",
        "confirm_clipboard_read",
        "copy_on_select",
        "command_bridge_enabled",
        "daemon_idle_cap_enabled",
        "daemon_idle_cap_minutes",
        "terminal_browser_executable",
        "terminal_browser_saved_executable",
        "local_link_destination",
    ]
    /// Owned sections whose unknown body lines are preserved via
    /// `extractSectionPreservation`. Unknown sub-tables under these roots
    /// (`[terminal.cursor]`, `[appearance.custom]`) are captured by the
    /// top-level pass so they are not silently dropped either.
    private static let linePreservedSectionRoots: Set<String> = ["terminal", "appearance"]

    /// Sections whose unrecognized keys get a log warning. `@TOMLDefault`
    /// means a typoed key name silently defaults instead of failing decode,
    /// so this diagnostic is the remaining typo-surfacing seam. `[terminal]`
    /// and `[appearance]` are excluded because unknown lines there are
    /// preserved passthrough by design (see `linePreservedSectionRoots`), and
    /// `[agent_integrations]` because its keys live in nested sub-tables this
    /// flat scan does not model.
    private static let diagnosedSectionKeys: [String: Set<String>] = [
        "general": Set(GeneralConfig.CodingKeys.allCases.map(\.rawValue)),
        "notifications": Set(NotificationConfig.CodingKeys.allCases.map(\.rawValue)),
        "agents": Set(AgentConfig.CodingKeys.allCases.map(\.rawValue)),
        "workspaces": Set(WorkspaceConfig.CodingKeys.allCases.map(\.rawValue)),
        "advanced": Set(AdvancedConfig.CodingKeys.allCases.map(\.rawValue)),
    ]

    public init() {}

    public func decode(_ data: Data) throws(ConfigLoadError) -> AwesoMuxConfig {
        guard data.count <= Self.maxInputSize else {
            throw Self.inputTooLargeError
        }

        guard let string = String(data: data, encoding: .utf8) else {
            throw .invalidValue(path: "$", message: "Input is not valid UTF-8")
        }

        return try decode(string)
    }

    public func decode(_ string: String) throws(ConfigLoadError) -> AwesoMuxConfig {
        guard string.utf8.count <= Self.maxInputSize else {
            throw Self.inputTooLargeError
        }

        do {
            let sourceLines =
                string
                .replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)
            let terminalPreservation = extractSectionPreservation(
                fromLines: sourceLines,
                sectionName: "terminal",
                ownedKeys: Self.ownedTerminalTableKeys
            )
            let appearancePreservation = extractSectionPreservation(
                fromLines: sourceLines,
                sectionName: "appearance",
                ownedKeys: AppearanceConfig.ownedTOMLKeys
            )
            var config = try configuredDecoder().decode(AwesoMuxConfig.self, from: string)
            try validate(config)
            config.unknownTopLevelTables = extractUnknownTopLevelTables(fromLines: sourceLines)
            config.unknownTerminalTableLines = terminalPreservation.unknownLines
            config.terminalTableLineLayout = terminalPreservation.layout
            config.unknownAppearanceTableLines = appearancePreservation.unknownLines
            config.appearanceTableLineLayout = appearancePreservation.layout
            logUnknownOwnedSectionKeys(inLines: sourceLines)
            return config
        } catch let error as ConfigLoadError {
            throw error
        } catch {
            throw normalize(error)
        }
    }

    /// Scans raw TOML for top-level `[table]` blocks whose name is not in
    /// `AwesoMuxConfig.knownTopLevelTableNames` and returns them keyed by
    /// table name with the raw body text. Conservative on purpose:
    /// arrays-of-tables (`[[name]]`) and bracketed-keys inside arrays are
    /// skipped to keep round-trip safety predictable.
    ///
    /// Dotted-key sub-tables of a known root (`[general.foo]`) are likewise
    /// skipped — EXCEPT roots in `linePreservedSectionRoots`: awesoMux owns a
    /// fixed set of keys inside those tables, so a hand-written
    /// `[terminal.cursor]` or `[appearance.custom]` would otherwise be dropped
    /// on the next rewrite. Those sub-tables are captured here (keyed by their
    /// full dotted name) and re-emitted intact.
    ///
    /// This is not a generic owned-section preservation pass. Unknown
    /// key/value lines inside owned sections are preserved separately by
    /// `extractSectionPreservation` for the sections that opt in.
    private func extractUnknownTopLevelTables(fromLines sourceLines: [String]) -> [String: String] {
        var captured: [String: [String]] = [:]
        var currentName: String?
        var currentBody: [String] = []
        var scan = TOMLValueScanState()

        func commit() {
            guard let name = currentName, !currentBody.isEmpty || !captured.keys.contains(name) else {
                currentName = nil
                currentBody = []
                return
            }
            captured[name, default: []].append(contentsOf: currentBody)
            currentBody = []
            currentName = nil
        }

        for rawLine in sourceLines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            let wasMidValue = scan.isMidValue
            advanceValueScan(&scan, over: rawLine)

            // A `[name]`-shaped line inside a multi-line string or an open
            // array is value content, not a table header — treating it as one
            // would split the value across two tables and brick the next load.
            if wasMidValue {
                if currentName != nil {
                    currentBody.append(rawLine)
                }
                continue
            }
            if let header = parseTableHeader(trimmed) {
                commit()
                let root = header.segments.first ?? ""
                let isUnknownRoot = !AwesoMuxConfig.knownTopLevelTableNames.contains(root)
                let isRetiredRoot = AwesoMuxConfig.retiredTopLevelTableNames.contains(root)
                // Roots whose bodies are line-preserved are owned; but an
                // unknown sub-table like `[terminal.cursor]` has no owner and
                // would be silently dropped, so capture it here keyed by its
                // full dotted name.
                let isUnknownOwnedSubtable = Self.linePreservedSectionRoots.contains(root) && header.segments.count > 1
                if (isUnknownRoot && !isRetiredRoot) || isUnknownOwnedSubtable {
                    currentName = header.serializedName
                }
            } else if currentName != nil {
                currentBody.append(rawLine)
            }
        }
        commit()

        return captured.mapValues {
            $0.joined(separator: "\n").trimmingCharacters(in: .newlines)
        }
    }

    /// Preserve raw body lines in an owned section when their normalized key is
    /// not one of that section's owned keys, so adopting structured keys does
    /// not erase hand-written settings that awesoMux does not understand.
    private func extractSectionPreservation(
        fromLines sourceLines: [String],
        sectionName: String,
        ownedKeys: Set<String>
    ) -> (unknownLines: String, layout: [SectionLineLayout]) {
        var isInSection = false
        var hasSeenSection = false
        var preserved: [String] = []
        var layout: [SectionLineLayout] = []
        var scan = TOMLValueScanState()
        var preserveMidValueLines = false

        for rawLine in sourceLines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            let wasMidValue = scan.isMidValue
            advanceValueScan(&scan, over: rawLine)

            // A `[name]`-shaped line inside a multi-line string or an open
            // array is value content, not a table header — treating it as one
            // would split the value across two tables and drop part of it.
            if wasMidValue {
                if preserveMidValueLines {
                    preserved.append(rawLine)
                    layout.append(.unknownLine(preserved.count - 1))
                }
                continue
            }

            if let header = parseTableHeader(trimmed) {
                // Latch onto the FIRST matching section only. A spec-compliant TOML
                // parser rejects a duplicate section before we get here, but
                // not merging bodies from a second one keeps this helper honest if
                // the caller ever changes — re-emitting both under one header
                // would manufacture duplicate keys the next load can't read.
                if header.segments == [sectionName], !hasSeenSection {
                    isInSection = true
                    hasSeenSection = true
                } else {
                    isInSection = false
                }
                preserveMidValueLines = false
                continue
            }

            guard isInSection else {
                preserveMidValueLines = false
                continue
            }
            let shouldPreserve = shouldPreserveUnknownSectionLine(trimmed, ownedKeys: ownedKeys)
            if shouldPreserve {
                preserved.append(rawLine)
                layout.append(.unknownLine(preserved.count - 1))
            } else if let key = normalizedSectionLineKey(trimmed) {
                layout.append(.knownKey(key))
            }
            preserveMidValueLines = scan.isMidValue && shouldPreserve
        }

        let unknownLines = preserved.joined(separator: "\n")
        guard !unknownLines.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ("", [])
        }
        return (unknownLines, layout)
    }

    private func shouldPreserveUnknownSectionLine(_ trimmed: String, ownedKeys: Set<String>) -> Bool {
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else {
            return true
        }
        guard let equalsIndex = trimmed.firstIndex(of: "=") else {
            return true
        }
        let key = normalizedTOMLDottedKey(
            trimmed[..<equalsIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        )
        return !ownedKeys.contains(key)
    }

    /// Diagnostic only — never changes decode semantics. Best-effort line
    /// scan: a key-shaped line inside a multi-line string value can produce a
    /// spurious warning, which is acceptable for a log message.
    private func logUnknownOwnedSectionKeys(inLines sourceLines: [String]) {
        for (section, key) in unknownOwnedSectionKeys(inLines: sourceLines) {
            configLogger.warning(
                "Unrecognized key '\(key, privacy: .public)' in [\(section, privacy: .public)]; possible typo — the owned setting falls back to its default"
            )
        }
    }

    /// Pure scan behind `logUnknownOwnedSectionKeys`: the `(section, key)`
    /// pairs it would warn about. Internal (not private) so the diagnostic
    /// logic stays directly testable — the logging side effect itself has no
    /// observable seam.
    func unknownOwnedSectionKeys(inLines sourceLines: [String]) -> [(section: String, key: String)] {
        var unknown: [(section: String, key: String)] = []
        var currentSection: String?

        for rawLine in sourceLines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if let header = parseTableHeader(trimmed) {
                currentSection = header.segments.joined(separator: ".")
                continue
            }
            guard let section = currentSection,
                let ownedKeys = Self.diagnosedSectionKeys[section],
                !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                let equalsIndex = trimmed.firstIndex(of: "=")
            else {
                continue
            }
            let key = normalizedTOMLDottedKey(
                trimmed[..<equalsIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            )
            if !ownedKeys.contains(key) {
                unknown.append((section, key))
            }
        }
        return unknown
    }

    private func normalizedSectionLineKey(_ trimmed: String) -> String? {
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
            let equalsIndex = trimmed.firstIndex(of: "=")
        else {
            return nil
        }
        return normalizedTOMLDottedKey(
            trimmed[..<equalsIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    // MARK: - Quote-aware raw-line scanners
    //
    // Three best-effort character walks share quote/escape semantics but serve
    // different goals: value continuation (`advanceValueScan`), dotted-key
    // splitting (`splitTOMLDottedKeySegments`), and table-header boundaries
    // (`parseTableHeader`). They are intentionally separate — not a full TOML
    // parser — but TOML string edge-case fixes should be applied consistently
    // across all three.

    /// Line-scan value-continuation state: inside a multi-line string (and
    /// which delimiter closes it) or inside an unbalanced array/inline-table
    /// bracket run. While mid-value, subsequent physical lines are value
    /// content — never table headers or new key/value pairs.
    private struct TOMLValueScanState {
        var multilineDelimiter: String?
        var bracketDepth = 0
        var comment: String?
        var isMidValue: Bool { multilineDelimiter != nil || bracketDepth > 0 }
    }

    /// Advances the value scan across one physical line. This is not a TOML
    /// parser — it only tracks enough structure (strings, escapes, brackets)
    /// to know whether the next line continues a value. Escapes matter: in a
    /// basic multi-line string a `\"` can never begin the closing `"""`, so
    /// a `\"""` line must not be read as a terminator. Literal `'''` strings
    /// have no escapes and are scanned verbatim.
    private func advanceValueScan(_ state: inout TOMLValueScanState, over line: String) {
        state.comment = nil
        let chars = Array(line)
        var index = 0

        func matches(_ delimiter: String) -> Bool {
            let delimiterChars = Array(delimiter)
            guard index + delimiterChars.count <= chars.count else { return false }
            return Array(chars[index..<index + delimiterChars.count]) == delimiterChars
        }

        while index < chars.count {
            if let delimiter = state.multilineDelimiter {
                if delimiter == "\"\"\"", chars[index] == "\\" {
                    index += 2
                    continue
                }
                if matches(delimiter) {
                    state.multilineDelimiter = nil
                    index += delimiter.count
                    continue
                }
                index += 1
                continue
            }

            switch chars[index] {
            case "#":
                state.comment = String(chars[index...])
                return
            case "\"":
                if matches("\"\"\"") {
                    state.multilineDelimiter = "\"\"\""
                    index += 3
                    continue
                }
                index += 1
                while index < chars.count {
                    if chars[index] == "\\" {
                        index += 2
                        continue
                    }
                    if chars[index] == "\"" {
                        index += 1
                        break
                    }
                    index += 1
                }
            case "'":
                if matches("'''") {
                    state.multilineDelimiter = "'''"
                    index += 3
                    continue
                }
                index += 1
                while index < chars.count, chars[index] != "'" {
                    index += 1
                }
                if index < chars.count {
                    index += 1
                }
            case "[", "{":
                state.bracketDepth += 1
                index += 1
            case "]", "}":
                state.bracketDepth = max(0, state.bracketDepth - 1)
                index += 1
            default:
                index += 1
            }
        }
    }

    /// Collapses all three TOML key/header forms — bare (`copy_on_select`),
    /// basic-string (`"copy_on_select"`, with escapes), and literal-string
    /// (`'copy_on_select'`) — to the single logical key the parser resolves
    /// them to. A quoted spelling of an owned key must not be preserved
    /// as an extra unknown line, or the next write can produce duplicate
    /// keys that fail to load.
    private func normalizedTOMLKey(_ text: String) -> String {
        guard text.count >= 2 else { return text }

        if text.first == "'", text.last == "'" {
            // Literal strings are verbatim by definition — no escape processing.
            return String(text.dropFirst().dropLast())
        }

        if text.first == "\"", text.last == "\"" {
            return unescapeTOMLBasicString(String(text.dropFirst().dropLast()))
        }

        return text
    }

    private func normalizedTOMLDottedKey(_ text: some StringProtocol) -> String {
        splitTOMLDottedKeySegments(String(text))
            .map { normalizedTOMLKey($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .joined(separator: ".")
    }

    /// Splits a dotted key on `.` outside quoted segments. See the quote-aware
    /// raw-line scanners section for sibling scanners that share the same
    /// quote/escape semantics.
    private func splitTOMLDottedKeySegments(_ text: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var isInBasicString = false
        var isInLiteralString = false
        var isEscapingBasicString = false

        for character in text {
            if isEscapingBasicString {
                current.append(character)
                isEscapingBasicString = false
                continue
            }

            if isInBasicString, character == "\\" {
                current.append(character)
                isEscapingBasicString = true
                continue
            }

            if character == "\"", !isInLiteralString {
                isInBasicString.toggle()
                current.append(character)
                continue
            }

            if character == "'", !isInBasicString {
                isInLiteralString.toggle()
                current.append(character)
                continue
            }

            if character == ".", !isInBasicString, !isInLiteralString {
                segments.append(current)
                current = ""
                continue
            }

            current.append(character)
        }

        segments.append(current)
        return segments
    }

    /// Unescapes the TOML basic-string escape set so a key like
    /// `"copy_on_select"` normalizes to `copy_on_select`. Malformed or
    /// unrecognized escapes are preserved literally rather than guessed at, so
    /// we never *mis*-fold an unknown key onto an owned one.
    private func unescapeTOMLBasicString(_ inner: String) -> String {
        guard inner.contains("\\") else { return inner }

        let chars = Array(inner)
        var result = ""
        var index = 0
        while index < chars.count {
            let char = chars[index]
            guard char == "\\" else {
                result.append(char)
                index += 1
                continue
            }

            index += 1
            guard index < chars.count else {
                result.append("\\")
                break
            }
            let escape = chars[index]
            index += 1
            switch escape {
            case "\"": result.append("\"")
            case "\\": result.append("\\")
            case "n": result.append("\n")
            case "t": result.append("\t")
            case "r": result.append("\r")
            case "b": result.append("\u{08}")
            case "f": result.append("\u{0C}")
            case "u", "U":
                let width = escape == "u" ? 4 : 8
                guard index + width <= chars.count,
                    let scalarValue = UInt32(String(chars[index..<index + width]), radix: 16),
                    let unicode = Unicode.Scalar(scalarValue)
                else {
                    result.append("\\")
                    result.append(escape)
                    continue
                }
                result.append(Character(unicode))
                index += width
            default:
                result.append("\\")
                result.append(escape)
            }
        }
        return result
    }

    private struct TOMLTableHeader {
        /// Decoded key segments for ownership decisions.
        let segments: [String]
        /// A TOML-valid spelling for preserving an unknown table on encode.
        let serializedName: String
    }

    /// Parses a stripped line as a standard (`[name]`) table header,
    /// tolerating a trailing `# comment`. Returns decoded segments and a
    /// TOML-valid serialized spelling, or
    /// `nil` for anything else (including the `[[name]]` array-of-tables
    /// shape, which we deliberately skip). Quote/escape tracking mirrors
    /// `splitTOMLDottedKeySegments` and `advanceValueScan`; see the
    /// quote-aware raw-line scanners section.
    private func parseTableHeader(_ trimmed: String) -> TOMLTableHeader? {
        guard trimmed.hasPrefix("[") && !trimmed.hasPrefix("[[") else {
            return nil
        }
        var quote: Character?
        var isEscaped = false
        var index = trimmed.index(after: trimmed.startIndex)
        var closeIndex: String.Index?
        while index < trimmed.endIndex {
            let character = trimmed[index]
            if let activeQuote = quote {
                if activeQuote == "\"" {
                    if isEscaped {
                        isEscaped = false
                    } else if character == "\\" {
                        isEscaped = true
                    } else if character == activeQuote {
                        quote = nil
                    }
                } else if character == activeQuote {
                    quote = nil
                }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "]" {
                closeIndex = index
                break
            }
            index = trimmed.index(after: index)
        }
        // Everything after the first unquoted `]` is allowed to be a TOML comment.
        guard let closeIndex else { return nil }
        let afterClose = trimmed[trimmed.index(after: closeIndex)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !afterClose.isEmpty && !afterClose.hasPrefix("#") {
            return nil
        }
        let inner = trimmed[trimmed.index(after: trimmed.startIndex)..<closeIndex]
        let rawSegments = splitTOMLDottedKeySegments(String(inner))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let segments = rawSegments.map(normalizedTOMLKey)
        // Bare-safe names can be normalized without changing their meaning;
        // quoted names keep their TOML spelling so dots and spaces remain one
        // segment when this unknown table is re-emitted.
        let serializedSegments = zip(rawSegments, segments).map { raw, decoded in
            isBareTOMLKey(decoded) ? decoded : raw
        }
        return TOMLTableHeader(
            segments: segments,
            serializedName: serializedSegments.joined(separator: ".")
        )
    }

    private func isBareTOMLKey(_ key: String) -> Bool {
        !key.isEmpty
            && key.utf8.allSatisfy {
                ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 95 || $0 == 45
            }
    }

    func updatingTerminalBrowser(
        in data: Data,
        from previous: TerminalConfig,
        executable: String?,
        savedExecutable: String?,
        linkDestination: TerminalConfig.LocalLinkDestination? = nil
    ) throws(ConfigLoadError) -> Data? {
        let current = try decode(data).terminal
        guard current.terminalBrowserExecutable == previous.terminalBrowserExecutable,
            current.terminalBrowserSavedExecutable == previous.terminalBrowserSavedExecutable
        else { return nil }
        if linkDestination != nil, current.localLinkDestination != previous.localLinkDestination { return nil }

        let enabledKey = TerminalConfig.CodingKeys.terminalBrowserExecutable.rawValue
        let savedKey = TerminalConfig.CodingKeys.terminalBrowserSavedExecutable.rawValue
        let destinationKey = TerminalConfig.CodingKeys.localLinkDestination.rawValue
        let replacements: [String: String?] =
            if let linkDestination {
                [destinationKey: linkDestination.rawValue]
            } else {
                [enabledKey: executable, savedKey: savedExecutable]
            }
        let keys = replacements.keys
        let encoder = TOMLEncoder()
        encoder.outputFormatting = [.sortedKeys]

        do {
            let text = String(decoding: data, as: UTF8.self)
            let newline = text.contains("\r\n") ? "\r\n" : "\n"
            let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            var output: [String] = []
            var scan = TOMLValueScanState()
            var section: [String] = []
            var insertion: Int?
            var usesDottedKeys = false
            var rewroteInlineTable = false
            var skipContinuation = false

            for line in lines {
                let continuesValue = scan.isMidValue
                advanceValueScan(&scan, over: line)
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if continuesValue {
                    if !skipContinuation {
                        output.append(line)
                    } else if let comment = scan.comment {
                        output.append(comment)
                    }
                    continue
                }
                skipContinuation = false
                if let header = parseTableHeader(trimmed) {
                    section = header.segments
                    output.append(line)
                    if section == ["terminal"] { insertion = output.count }
                    continue
                } else if trimmed.hasPrefix("[[") {
                    section = [trimmed]
                }
                guard let equals = trimmed.firstIndex(of: "="), !trimmed.hasPrefix("#") else {
                    output.append(line)
                    continue
                }
                let assignment = splitTOMLDottedKeySegments(String(trimmed[..<equals])).map {
                    normalizedTOMLKey($0.trimmingCharacters(in: .whitespaces))
                }
                let path = section + assignment
                if path == ["terminal"], section.isEmpty {
                    var table = try configuredDecoder().decode([String: TOMLValue].self, from: text)
                    guard case .table(var terminal) = table.removeValue(forKey: "terminal") else {
                        throw ConfigLoadError.invalidValue(path: "terminal", message: "Expected a table")
                    }
                    for key in keys { terminal[key] = (replacements[key] ?? nil).map(TOMLValue.string) }
                    // A mixed array makes the encoder serialize the table inline.
                    let wrapped = try encoder.encodeToString(["terminal": TOMLValue.array([.table(terminal), .integer(0)])])
                    let inline = wrapped.dropFirst("terminal = [".count).dropLast(", 0]\n".count)
                    output.append("terminal = \(inline)" + (scan.comment.map { " " + $0 } ?? ""))
                    rewroteInlineTable = true
                    skipContinuation = true
                } else if path.count == 2, path.first == "terminal", keys.contains(path[1]) {
                    if section.isEmpty {
                        usesDottedKeys = true
                        insertion = output.count
                    }
                    if let comment = scan.comment { output.append(comment) }
                    skipContinuation = true
                } else {
                    if section.isEmpty, path.count > 1, path.first == "terminal", insertion == nil {
                        usesDottedKeys = true
                        insertion = output.count
                    }
                    output.append(line)
                }
            }

            if !rewroteInlineTable {
                let encoded = try encoder.encodeToString(replacements.compactMapValues { $0 }).split(separator: "\n").map {
                    usesDottedKeys ? "terminal." + $0 : String($0)
                }
                if let insertion {
                    output.insert(contentsOf: encoded, at: insertion)
                } else {
                    if output.last != "" { output.append("") }
                    output.append("[terminal]")
                    output.append(contentsOf: encoded)
                    output.append("")
                }
            }

            let updated = Data(output.joined(separator: newline).utf8)
            let verified = try decode(updated).terminal
            guard verified.terminalBrowserExecutable == executable, verified.terminalBrowserSavedExecutable == savedExecutable,
                verified.localLinkDestination == (linkDestination ?? current.localLinkDestination)
            else {
                throw ConfigLoadError.invalidValue(path: "terminal", message: "Could not update the Browser executable")
            }
            return updated
        } catch let error as ConfigLoadError {
            throw error
        } catch {
            throw normalize(error)
        }
    }

    public func encode(_ config: AwesoMuxConfig) throws(ConfigLoadError) -> Data {
        guard let data = try encodeString(config).data(using: .utf8) else {
            throw .invalidValue(path: "$", message: "Unable to encode config as UTF-8")
        }
        // Refuse to write a config bigger than the parser can read back.
        // Growable tables also enforce the per-table key cap in validate().
        guard data.count <= Self.maxInputSize else {
            throw .invalidValue(
                path: "$",
                message: "Encoded config exceeds maximum size of \(Self.maxInputSize) bytes"
            )
        }
        return data
    }

    public func encodeString(_ config: AwesoMuxConfig) throws(ConfigLoadError) -> String {
        do {
            try validate(config)

            let encoder = TOMLEncoder()
            encoder.keyEncodingStrategy = .useDefaultKeys
            encoder.outputFormatting = [.sortedKeys]
            let structured = try encoder.encodeToString(config)
            let withTerminalExtras = appendSectionExtraLines(
                structured,
                sectionName: "terminal",
                extras: config.unknownTerminalTableLines,
                layout: config.terminalTableLineLayout
            )
            let withAppearanceExtras = appendSectionExtraLines(
                withTerminalExtras,
                sectionName: "appearance",
                extras: config.unknownAppearanceTableLines,
                layout: config.appearanceTableLineLayout
            )
            return appendUnknownTopLevelTables(withAppearanceExtras, extras: config.unknownTopLevelTables)
        } catch let error as ConfigLoadError {
            throw error
        } catch {
            throw normalize(error)
        }
    }

    private func appendUnknownTopLevelTables(_ structured: String, extras: [String: String]) -> String {
        guard !extras.isEmpty else { return structured }

        let trimmed = structured.trimmingCharacters(in: .whitespacesAndNewlines)
        let sortedExtras = extras.sorted { $0.key < $1.key }
        let blocks = sortedExtras.map { name, body -> String in
            let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmedBody.isEmpty ? "[\(name)]" : "[\(name)]\n\(trimmedBody)"
        }
        return trimmed + "\n\n" + blocks.joined(separator: "\n\n") + "\n"
    }

    private func appendSectionExtraLines(
        _ structured: String,
        sectionName: String,
        extras: String,
        layout: [SectionLineLayout]
    ) -> String {
        guard !extras.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return structured
        }

        var lines =
            structured
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        // A prior splice call (e.g. terminal, before appearance) may have
        // inserted a header-shaped line as part of a preserved multiline
        // value. Guard every header candidate against value-scan state —
        // mirrors the decode-side guard in `extractSectionPreservation` — so
        // that line is read as content, not a real table boundary.
        var scan = TOMLValueScanState()
        let isRealHeaderCandidate: [Bool] = lines.map { line in
            let wasMidValue = scan.isMidValue
            advanceValueScan(&scan, over: line)
            return !wasMidValue
        }

        guard
            let sectionHeaderIndex = lines.indices.first(where: { index in
                isRealHeaderCandidate[index]
                    && parseTableHeader(lines[index].trimmingCharacters(in: .whitespacesAndNewlines))?.segments == [sectionName]
            })
        else {
            return structured.trimmingCharacters(in: .whitespacesAndNewlines)
                + "\n\n[\(sectionName)]\n\(extras)\n"
        }

        var insertIndex = lines.index(after: sectionHeaderIndex)
        while insertIndex < lines.endIndex {
            let trimmed = lines[insertIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            if isRealHeaderCandidate[insertIndex], parseTableHeader(trimmed) != nil {
                break
            }
            insertIndex = lines.index(after: insertIndex)
        }

        let extraLines = extras.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !layout.isEmpty else {
            lines.insert(contentsOf: extraLines, at: insertIndex)
            return lines.joined(separator: "\n")
        }

        let generatedLines = Array(lines[lines.index(after: sectionHeaderIndex)..<insertIndex])
        let generatedByKey: [String: String] = Dictionary(
            uniqueKeysWithValues: generatedLines.compactMap { line in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let key = normalizedSectionLineKey(trimmed) else { return nil }
                return (key, line)
            }
        )

        var rebuiltBody: [String] = []
        var usedGeneratedKeys: Set<String> = []
        var usedUnknownLineIndexes: Set<Int> = []

        for item in layout {
            switch item {
            case .knownKey(let key):
                guard let line = generatedByKey[key], !usedGeneratedKeys.contains(key) else {
                    continue
                }
                rebuiltBody.append(line)
                usedGeneratedKeys.insert(key)
            case .unknownLine(let index):
                guard extraLines.indices.contains(index), !usedUnknownLineIndexes.contains(index) else {
                    continue
                }
                rebuiltBody.append(extraLines[index])
                usedUnknownLineIndexes.insert(index)
            }
        }

        for line in generatedLines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let key = normalizedSectionLineKey(trimmed) {
                guard !usedGeneratedKeys.contains(key) else { continue }
                rebuiltBody.append(line)
                usedGeneratedKeys.insert(key)
            } else if !trimmed.isEmpty
                || rebuiltBody.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != true
            {
                rebuiltBody.append(line)
            }
        }
        rebuiltBody.append(
            contentsOf: extraLines.enumerated().compactMap { index, line in
                usedUnknownLineIndexes.contains(index) ? nil : line
            })

        lines.replaceSubrange(lines.index(after: sectionHeaderIndex)..<insertIndex, with: rebuiltBody)
        return lines.joined(separator: "\n")
    }

    private func configuredDecoder() -> TOMLDecoder {
        let decoder = TOMLDecoder()
        decoder.keyDecodingStrategy = .useDefaultKeys
        decoder.limits = TOMLDecoder.DecodingLimits(
            maxInputSize: Self.maxInputSize,
            maxDepth: 16,
            maxTableKeys: Self.maxTableKeys,
            maxArrayLength: 256,
            maxStringLength: 8 * 1024
        )
        return decoder
    }

    private func validate(_ config: AwesoMuxConfig) throws(ConfigLoadError) {
        try config.appearance.validate()
        try config.workspaces.validate()

        let version = config.advanced.configSchemaVersion
        guard version >= AdvancedConfig.minimumConfigSchemaVersion else {
            throw .invalidValue(
                path: "advanced.config_schema_version",
                message: "Schema version must be at least \(AdvancedConfig.minimumConfigSchemaVersion)"
            )
        }

        guard version <= AdvancedConfig.supportedConfigSchemaVersion else {
            throw .unsupportedSchemaVersion(version)
        }
    }

    private func normalize(_ error: any Error) -> ConfigLoadError {
        if let tomlError = error as? TOMLDecodingError {
            return normalize(tomlError)
        }

        if let decodingError = error as? DecodingError {
            return normalize(decodingError)
        }

        if let encodingError = error as? TOMLEncodingError {
            return .invalidValue(path: "$", message: encodingError.description)
        }

        return .invalidValue(path: "$", message: String(describing: error))
    }

    private func normalize(_ error: TOMLDecodingError) -> ConfigLoadError {
        switch error {
        case .invalidSyntax(let line, let column, let message):
            return .invalidSyntax(line: line, column: column, message: message)
        case .typeMismatch(let expected, let found, let codingPath):
            return .invalidValue(
                path: pathDescription(codingPath),
                message: "Expected \(expected), found \(found)"
            )
        case .keyNotFound(let key, let availableKeys):
            return .invalidValue(
                path: key.stringValue,
                message: "Required key is missing. Available keys: \(availableKeys.joined(separator: ", "))"
            )
        case .valueNotFound(let type, let codingPath):
            return .invalidValue(
                path: pathDescription(codingPath),
                message: "Expected value of type \(type)"
            )
        case .dataCorrupted(let message, let codingPath):
            return .invalidValue(path: pathDescription(codingPath), message: message)
        case .invalidData(let message):
            return .invalidValue(path: "$", message: message)
        }
    }

    private func normalize(_ error: DecodingError) -> ConfigLoadError {
        switch error {
        case .typeMismatch(let type, let context):
            return .invalidValue(
                path: pathDescription(context.codingPath),
                message: "Expected \(type): \(context.debugDescription)"
            )
        case .valueNotFound(let type, let context):
            return .invalidValue(
                path: pathDescription(context.codingPath),
                message: "Expected \(type): \(context.debugDescription)"
            )
        case .keyNotFound(let key, let context):
            return .invalidValue(
                path: pathDescription(context.codingPath + [key]),
                message: context.debugDescription
            )
        case .dataCorrupted(let context):
            return .invalidValue(
                path: pathDescription(context.codingPath),
                message: context.debugDescription
            )
        @unknown default:
            return .invalidValue(path: "$", message: String(describing: error))
        }
    }

    private func pathDescription(_ codingPath: [any CodingKey]) -> String {
        guard !codingPath.isEmpty else {
            return "$"
        }

        return codingPath.map { key in
            if let intValue = key.intValue {
                return "[\(intValue)]"
            }
            return key.stringValue
        }
        .joined(separator: ".")
    }
}
