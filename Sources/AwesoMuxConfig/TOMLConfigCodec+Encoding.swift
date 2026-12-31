import Foundation
import TOML

extension TOMLConfigCodec {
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
        let rebuiltBody = rebuildBody(generatedLines: generatedLines, extraLines: extraLines, layout: layout)
        lines.replaceSubrange(lines.index(after: sectionHeaderIndex)..<insertIndex, with: rebuiltBody)
        return lines.joined(separator: "\n")
    }

    private func rebuildBody(generatedLines: [String], extraLines: [String], layout: [SectionLineLayout]) -> [String] {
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

        return rebuiltBody
    }
}
