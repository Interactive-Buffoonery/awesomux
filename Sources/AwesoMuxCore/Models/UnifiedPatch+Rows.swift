extension UnifiedPatch {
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
        // The patch-wide source line distinguishes repeated or malformed hunks.
        public let id: Int
        public let kind: Kind
        public let text: String
        public let oldLine: Int?
        public let newLine: Int?
    }

    public struct ProviderFile: Sendable {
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
}

extension UnifiedPatch.Row {
    public enum Kind: Equatable, Sendable {
        case context
        case addition
        case deletion
        case noNewline
    }
}

extension UnifiedPatch.ProviderFile {
    public enum Status: Equatable, Sendable {
        case added
        case modified
        case deleted
    }
}
