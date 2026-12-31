import Foundation
import TOML

extension TOMLConfigCodec {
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
    struct TOMLValueScanState {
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
    func advanceValueScan(_ state: inout TOMLValueScanState, over line: String) {
        state.comment = nil
        let chars = Array(line)
        var index = 0

        func advanceMultiline(_ delimiter: String) {
            if delimiter == "\"\"\"", chars[index] == "\\" {
                index += 2
                return
            }
            if chars[index...].starts(with: delimiter) {
                state.multilineDelimiter = nil
                index += delimiter.count
                return
            }
            index += 1
        }

        while index < chars.count {
            if let delimiter = state.multilineDelimiter {
                advanceMultiline(delimiter)
                continue
            }

            switch chars[index] {
            case "#":
                state.comment = String(chars[index...])
                return
            case "\"":
                if chars[index...].starts(with: "\"\"\"") {
                    state.multilineDelimiter = "\"\"\""
                    index += 3
                    continue
                }
                index = endOfBasicString(in: chars, after: index)
            case "'":
                if chars[index...].starts(with: "'''") {
                    state.multilineDelimiter = "'''"
                    index += 3
                    continue
                }
                index = endOfLiteralString(in: chars, after: index)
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

    private func endOfBasicString(in chars: [Character], after start: Int) -> Int {
        var index = start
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
        return index
    }

    private func endOfLiteralString(in chars: [Character], after start: Int) -> Int {
        var index = start
        index += 1
        while index < chars.count, chars[index] != "'" {
            index += 1
        }
        if index < chars.count {
            index += 1
        }
        return index
    }

    /// Collapses all three TOML key/header forms — bare (`copy_on_select`),
    /// basic-string (`"copy_on_select"`, with escapes), and literal-string
    /// (`'copy_on_select'`) — to the single logical key the parser resolves
    /// them to. A quoted spelling of an owned key must not be preserved
    /// as an extra unknown line, or the next write can produce duplicate
    /// keys that fail to load.
    func normalizedTOMLKey(_ text: String) -> String {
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

    func normalizedTOMLDottedKey(_ text: some StringProtocol) -> String {
        splitTOMLDottedKeySegments(String(text))
            .map { normalizedTOMLKey($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .joined(separator: ".")
    }

    /// Splits a dotted key on `.` outside quoted segments. See the quote-aware
    /// raw-line scanners section for sibling scanners that share the same
    /// quote/escape semantics.
    func splitTOMLDottedKeySegments(_ text: String) -> [String] {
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
            if let decoded = simpleEscape(escape) {
                result.append(decoded)
                continue
            }
            switch escape {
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

    private func simpleEscape(_ escape: Character) -> Character? {
        switch escape {
        case "\"": "\""
        case "\\": "\\"
        case "n": "\n"
        case "t": "\t"
        case "r": "\r"
        case "b": "\u{08}"
        case "f": "\u{0C}"
        default: nil
        }
    }

    private func closingBracket(in trimmed: String) -> String.Index? {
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
        return closeIndex
    }

    struct TOMLTableHeader {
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
    func parseTableHeader(_ trimmed: String) -> TOMLTableHeader? {
        guard trimmed.hasPrefix("[") && !trimmed.hasPrefix("[[") else {
            return nil
        }
        // Everything after the first unquoted `]` is allowed to be a TOML comment.
        guard let closeIndex = closingBracket(in: trimmed) else { return nil }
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
}
