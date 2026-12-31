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

    func normalizedSectionLineKey(_ trimmed: String) -> String? {
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
            let equalsIndex = trimmed.firstIndex(of: "=")
        else {
            return nil
        }
        return normalizedTOMLDottedKey(
            trimmed[..<equalsIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}

extension TOMLConfigCodec {
    func configuredDecoder() -> TOMLDecoder {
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

    func validate(_ config: AwesoMuxConfig) throws(ConfigLoadError) {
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
}
