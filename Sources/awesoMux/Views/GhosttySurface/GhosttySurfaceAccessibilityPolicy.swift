import Foundation

enum GhosttySurfaceAccessibilityPolicy {
    // Each hard line break in the native snapshot is one LF. AX offsets count
    // UTF-16 code units, including offsets within a composed character.
    static func lineIndex(forCharacterIndex index: Int, in content: String) -> Int {
        content.utf16.prefix(max(0, index)).count { $0 == 10 }
    }

    static func range(forLine line: Int, in content: String) -> NSRange {
        var start = 0
        var current = 0
        for (offset, unit) in content.utf16.enumerated() where unit == 10 {
            if current == line { return NSRange(location: start, length: offset + 1 - start) }
            current += 1
            start = offset + 1
        }
        guard line == current else { return NSRange(location: NSNotFound, length: 0) }
        return NSRange(location: start, length: content.utf16.count - start)
    }

    static func substring(for range: NSRange, in content: String) -> String? {
        guard range.location >= 0, range.length >= 0,
            range.location <= content.utf16.count, range.length <= content.utf16.count - range.location,
            let swiftRange = Range(range, in: content)
        else { return nil }
        return String(content[swiftRange])
    }
}
