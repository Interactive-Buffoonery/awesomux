import Foundation
import TOML

extension TOMLConfigCodec {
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
        do {
            guard let text = String(data: data, encoding: .utf8) else {
                throw ConfigLoadError.invalidValue(path: "$", message: "Input is not valid UTF-8")
            }
            let newline = text.contains("\r\n") ? "\r\n" : "\n"
            let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            var edit = BrowserEdit()
            for line in lines {
                try edit.consume(line, codec: self, text: text, replacements: replacements)
            }
            let output = try edit.finish(replacements: replacements)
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

    private struct BrowserEdit {
        let encoder: TOMLEncoder = {
            let encoder = TOMLEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return encoder
        }()
        var output: [String] = []
        var scan = TOMLValueScanState()
        var section: [String] = []
        var insertion: Int?
        var usesDottedKeys = false
        var rewroteInlineTable = false
        var skipContinuation = false

        mutating func consume(_ line: String, codec: TOMLConfigCodec, text: String, replacements: [String: String?]) throws {
            let continuesValue = scan.isMidValue
            codec.advanceValueScan(&scan, over: line)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if continuesValue {
                if !skipContinuation {
                    output.append(line)
                } else if let comment = scan.comment {
                    output.append(comment)
                }
                return
            }
            skipContinuation = false
            if let header = codec.parseTableHeader(trimmed) {
                section = header.segments
                output.append(line)
                if section == ["terminal"] { insertion = output.count }
                return
            } else if trimmed.hasPrefix("[[") {
                section = [trimmed]
            }
            guard let equals = trimmed.firstIndex(of: "="), !trimmed.hasPrefix("#") else {
                output.append(line)
                return
            }
            let assignment = codec.splitTOMLDottedKeySegments(String(trimmed[..<equals])).map {
                codec.normalizedTOMLKey($0.trimmingCharacters(in: .whitespaces))
            }
            let path = section + assignment
            if path == ["terminal"], section.isEmpty {
                try rewriteInlineTable(codec: codec, text: text, replacements: replacements)
            } else {
                recordAssignment(line, path: path, replacements: replacements)
            }
        }

        mutating func rewriteInlineTable(codec: TOMLConfigCodec, text: String, replacements: [String: String?]) throws {
            var table = try codec.configuredDecoder().decode([String: TOMLValue].self, from: text)
            guard case .table(var terminal) = table.removeValue(forKey: "terminal") else {
                throw ConfigLoadError.invalidValue(path: "terminal", message: "Expected a table")
            }
            for key in replacements.keys { terminal[key] = (replacements[key] ?? nil).map(TOMLValue.string) }
            // A mixed array makes the encoder serialize the table inline.
            let wrapped = try encoder.encodeToString(["terminal": TOMLValue.array([.table(terminal), .integer(0)])])
            let inline = wrapped.dropFirst("terminal = [".count).dropLast(", 0]\n".count)
            output.append("terminal = \(inline)" + (scan.comment.map { " " + $0 } ?? ""))
            rewroteInlineTable = true
            skipContinuation = true
        }

        mutating func recordAssignment(_ line: String, path: [String], replacements: [String: String?]) {
            if path.count == 2, path.first == "terminal", replacements.keys.contains(path[1]) {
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

        mutating func finish(replacements: [String: String?]) throws -> [String] {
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
            return output
        }
    }
}
