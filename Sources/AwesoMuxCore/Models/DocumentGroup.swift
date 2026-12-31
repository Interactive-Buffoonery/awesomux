import Foundation

/// An entry in the workspace tab group.
public enum PaneTab: Identifiable, Hashable, Sendable {
    case document(DocumentPane)
    case terminal(TerminalPane)

    public var id: UUID {
        switch self {
        case let .document(document): document.id
        case let .terminal(pane): pane.id
        }
    }

    public var document: DocumentPane? {
        if case let .document(document) = self { return document }
        return nil
    }

    public var terminal: TerminalPane? {
        if case let .terminal(pane) = self { return pane }
        return nil
    }
}

extension PaneTab: Codable {
    private enum CodingKeys: String, CodingKey { case terminal }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.terminal) {
            guard (decoder.userInfo[.snapshotSchemaVersion] as? Int ?? 0) >= 8 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .terminal, in: container,
                    debugDescription: "Terminal tabs require snapshot schema v8"
                )
            }
            let pane = try container.decode(TerminalPane.self, forKey: .terminal)
            guard pane.hasExplicitExecutionPlan else {
                throw DecodingError.dataCorruptedError(
                    forKey: .terminal, in: container,
                    debugDescription: "Terminal tab lacks an execution plan"
                )
            }
            self = .terminal(pane)
        } else {
            self = .document(try DocumentPane(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case let .document(document):
            try document.encode(to: encoder)
        case let .terminal(pane):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(pane, forKey: .terminal)
        }
    }
}

public struct DocumentGroup: Identifiable, Hashable, Sendable {
    public struct Companion: Codable, Hashable, Sendable {
        public var tabID: UUID
        public var anchorPaneID: TerminalPane.ID
        public var firstFraction: Double
    }

    public internal(set) var companion: Companion?
    public var companionTab: PaneTab? { entries.first { $0.id == companion?.tabID } }
    public var stripEntries: [PaneTab] { entries.filter { $0.id != companion?.tabID } }

    public var tabToShowSideBySide: PaneTab? {
        guard companion == nil, entries.count >= 2 else { return nil }
        let selected = entries.first { $0.id == selectedTabID }
        if selected?.terminal?.isBrowser == true {
            return entries.first { $0.document?.issueIdentity != nil }
                ?? entries.first { $0.id != selectedTabID }
        }
        return selected
    }

    mutating func normalizeCompanion(anchorExists: Bool = true) {
        if let companion,
            !anchorExists || entries.count < 2 || companionTab == nil
                || !TerminalSplit.fractionRange.contains(companion.firstFraction)
        {
            self.companion = nil
        }
        if selectedTabID == companion?.tabID || !entries.contains(where: { $0.id == selectedTabID }) {
            selectedTabID = entries.first(where: { $0.id != companion?.tabID })?.id
        }
    }

    func reidentified(id: UUID, entries: [PaneTab]) -> Self {
        let selectedIndex = self.entries.firstIndex { $0.id == selectedTabID } ?? 0
        var group = Self(id: id, entries: entries, selectedTabID: entries[selectedIndex].id)
        if var companion, let index = self.entries.firstIndex(where: { $0.id == companion.tabID }) {
            companion.tabID = entries[index].id
            group.companion = companion
        }
        return group
    }

    public let id: UUID
    public internal(set) var entries: [PaneTab]

    public var tabs: [DocumentPane] { entries.compactMap(\.document) }
    public var selectedTabID: DocumentPane.ID?
    /// Runtime-only terminal association for an empty Files browser.
    public var browserSourcePaneID: TerminalPane.ID?

    public init(id: UUID = UUID(), tabs: [DocumentPane], selectedTabID: DocumentPane.ID) {
        self.init(id: id, entries: tabs.map(PaneTab.document), selectedTabID: selectedTabID)
    }

    public init(id: UUID = UUID(), entries: [PaneTab], selectedTabID: UUID) {
        precondition(!entries.isEmpty, "DocumentGroup must contain at least one tab")
        self.id = id
        self.entries = entries
        self.selectedTabID = entries.contains { $0.id == selectedTabID } ? selectedTabID : entries[0].id
        browserSourcePaneID = nil
    }

    public var selectedTerminal: TerminalPane? {
        entries.first(where: { $0.id == selectedTabID })?.terminal
    }

    mutating func replaceEntry(at index: Int, with replacement: PaneTab) {
        if entries[index].id == selectedTabID {
            selectedTabID = replacement.id
        }
        if companion?.tabID == entries[index].id {
            companion?.tabID = replacement.id
        }
        entries[index] = replacement
    }

    mutating func removeEntry(at index: Int) {
        let removed = entries.remove(at: index)
        if removed.id == selectedTabID {
            let stripIndex = entries.prefix(index).filter { $0.id != companion?.tabID }.count
            let remaining = stripEntries
            selectedTabID = remaining.isEmpty ? nil : remaining[min(stripIndex, remaining.count - 1)].id
        }
        normalizeCompanion()
    }

    mutating func mapDocuments(_ transform: (DocumentPane) -> DocumentPane) {
        for index in entries.indices {
            if let document = entries[index].document {
                replaceEntry(at: index, with: .document(transform(document)))
            }
        }
    }

    public init(id: UUID = UUID(), browsingFrom paneID: TerminalPane.ID) {
        self.id = id
        entries = []
        selectedTabID = nil
        browserSourcePaneID = paneID
    }

    public var isBrowserOnly: Bool {
        entries.isEmpty
    }

    public var selectedTab: DocumentPane? {
        entries.first(where: { $0.id == selectedTabID })?.document
    }

    public func tab(id: DocumentPane.ID) -> DocumentPane? {
        entries.first(where: { $0.id == id })?.document
    }

    public func tab(forNormalizedURL normalizedURL: URL) -> DocumentPane? {
        tabs.first(where: {
            $0.remoteResourceIdentity == nil && $0.pullRequestIdentity == nil && $0.issueIdentity == nil
                && $0.fileURL.standardizedFileURL == normalizedURL
        })
    }

    public func tab(forRemoteResource identity: ResourceIdentity) -> DocumentPane? {
        tabs.first(where: { $0.remoteResourceIdentity == identity })
    }

    /// Returns nil when there is no other tab to select.
    public func adjacentTabID(offset: Int) -> DocumentPane.ID? {
        let entries = stripEntries
        guard entries.count > 1,
            let index = entries.firstIndex(where: { $0.id == selectedTabID })
        else {
            return nil
        }
        let count = entries.count
        return entries[((index + offset) % count + count) % count].id
    }
}

extension DocumentGroup: Codable {
    static let emptyAfterRecoveryDescription =
        "DocumentGroup has no valid tabs after dropping malformed entries"

    private enum CodingKeys: String, CodingKey {
        case id
        case tabs
        case selectedTabID
        case companion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var tabsContainer = try container.nestedUnkeyedContainer(forKey: .tabs)
        var entries: [PaneTab] = []
        while !tabsContainer.isAtEnd {
            let tabDecoder = try tabsContainer.superDecoder()
            do {
                entries.append(try PaneTab(from: tabDecoder))
            } catch {
                (decoder.userInfo[.snapshotDecodeRecoveryRecorder]
                    as? SessionSnapshotDecodeRecoveryRecorder)?.recordDroppedDocumentTab()
            }
        }
        // Keep decode catchable: empty groups are invalid, while a stale
        // selectedTabID is disposable UI state and clamps in init.
        guard !entries.isEmpty else {
            throw EmptyDocumentGroupDecodingError()
        }
        self.init(
            id: try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
            entries: entries,
            selectedTabID: (try? container.decode(UUID.self, forKey: .selectedTabID))
                ?? entries[0].id
        )
        companion = try? container.decode(Companion.self, forKey: .companion)
        normalizeCompanion()
    }

    public func encode(to encoder: Encoder) throws {
        guard !entries.isEmpty else {
            throw EncodingError.invalidValue(
                self,
                EncodingError.Context(
                    codingPath: encoder.codingPath,
                    debugDescription: "Browser-only DocumentGroup values are runtime-only"
                )
            )
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(entries, forKey: .tabs)
        try container.encodeIfPresent(selectedTabID, forKey: .selectedTabID)
        try container.encodeIfPresent(companion, forKey: .companion)
    }
}

struct EmptyDocumentGroupDecodingError: Error {}
