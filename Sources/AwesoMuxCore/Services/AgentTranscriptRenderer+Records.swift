import AwesoMuxBridgeProtocol
import Foundation
import SecureFileIO

extension AgentTranscriptRenderer {
    /// Walks a fixed descriptor range newest-first. Chunk boundaries can split
    /// a record anywhere, including inside UTF-8, so only complete lines are
    /// passed to the decoder. Oversize lines retain only their byte count.
    struct ReverseRecords {
        private static let chunkBytes: UInt64 = 64 * 1024
        private static let newline = UInt8(ascii: "\n")

        let handle: SecureFileReadHandle
        let start: UInt64
        let dropsLeadingFragment: Bool
        private var offset: UInt64
        private var buffer = Data()
        private(set) var readShort = false
        private(set) var droppedFragmentBytes: Int?

        init(handle: SecureFileReadHandle, start: UInt64, end: UInt64, dropsLeadingFragment: Bool) {
            self.handle = handle
            self.start = start
            self.dropsLeadingFragment = dropsLeadingFragment
            offset = end
        }

        mutating func next() throws(SecureFileReadError) -> (count: Int, data: Data?)? {
            var count = 0
            var parts: [Data] = []
            while !buffer.isEmpty || offset > start {
                if buffer.isEmpty {
                    let lower = offset - min(offset - start, Self.chunkBytes)
                    buffer = try handle.readRange(lower..<offset)
                    guard buffer.count == Int(offset - lower) else {
                        readShort = true
                        return nil
                    }
                    offset = lower
                }

                let separator = buffer.withUnsafeBytes { (rawBytes: UnsafeRawBufferPointer) in
                    rawBytes.lastIndex(of: Self.newline).map { buffer.startIndex + $0 }
                }
                let part = buffer[(separator.map { $0 + 1 } ?? buffer.startIndex)...]
                buffer = buffer[..<(separator ?? buffer.startIndex)]
                if separator != nil, count == 0, !part.isEmpty {
                    return (part.count, part.count <= maximumRecordBytes ? part : nil)
                }

                count += part.count
                if count > maximumRecordBytes {
                    if !parts.isEmpty { parts.removeAll() }
                } else if !part.isEmpty {
                    parts.append(part)
                }
                if separator != nil, count > 0 { return (count, Self.join(parts)) }
            }

            guard count > 0 else { return nil }
            if dropsLeadingFragment {
                droppedFragmentBytes = count
                return nil
            }
            return (count, Self.join(parts))
        }

        private static func join(_ parts: [Data]) -> Data? {
            guard let first = parts.first else { return nil }
            if parts.count == 1 { return first }
            var line = Data()
            for part in parts.reversed() { line.append(part) }
            return line
        }
    }

    struct JSONLOutput {
        let chrome: Chrome
        let header: String
        let truncationNotice: String
        let emptyWindowNotice: String
        let branchUnavailableNotice: String
        private var remaining: Int
        private var isTruncated: Bool
        private var chunks: [String] = []

        var isEmpty: Bool { chunks.isEmpty }

        init(
            chrome: Chrome, sessionID: String, budgetBytes: Int, hasEarlierBytes: Bool,
            branchUnavailable: Bool = false
        ) {
            self.chrome = chrome
            header = AgentTranscriptRenderer.header(chrome: chrome, sessionID: sessionID)
            truncationNotice = AgentTranscriptRenderer.truncationNotice(chrome)
            emptyWindowNotice = AgentTranscriptRenderer.emptyWindowNotice(chrome)
            branchUnavailableNotice = branchUnavailable ? italicNotice(chrome.branchUnavailableNotice) : ""
            // Reserve space for every notice before admitting any content.
            let reserved =
                header.utf8.count + truncationNotice.utf8.count + emptyWindowNotice.utf8.count
                + branchUnavailableNotice.utf8.count
            remaining = budgetBytes - reserved
            isTruncated = hasEarlierBytes
        }

        mutating func append(_ chunk: String) -> Bool {
            let cost = chunk.utf8.count
            guard cost <= remaining else {
                isTruncated = true
                return false
            }
            remaining -= cost
            chunks.append(chunk)
            return true
        }

        mutating func finish(droppedFragmentBytes: Int?) -> Rendered {
            // A final window may still start inside an enormous record. If no
            // turn fit, show the fragment's measured lower bound.
            if chunks.isEmpty, let droppedFragmentBytes {
                let marker = fragmentElisionMarker(atLeastBytes: droppedFragmentBytes, chrome: chrome)
                if marker.utf8.count <= remaining { chunks.append(marker) }
            }

            var text = header
            if isTruncated { text += truncationNotice }
            text += branchUnavailableNotice
            if chunks.isEmpty { text += emptyWindowNotice }
            text += chunks.reversed().joined()
            return Rendered(text: text, renderedRecordCount: chunks.count, isTruncated: isTruncated)
        }
    }
}
