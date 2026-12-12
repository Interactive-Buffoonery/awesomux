import Foundation

enum GhosttySurfaceAccessibilityPolicy {
    /// At the bottom, history growth indicates output. Before the screen fills,
    /// require a new line appended to the previous text so editing the prompt,
    /// redrawing a footer, and replacing a progress row stay quiet.
    static func hasNewOutput(
        from oldText: String, to newText: String, previous: SurfaceScrollbar, current: SurfaceScrollbar
    ) -> Bool {
        guard previous.rowsBelowVisibleStart == 0, current.rowsBelowVisibleStart == 0,
            previous.length == current.length
        else { return false }
        if current.total != previous.total {
            guard current.total > previous.total else { return false }
            // A soft wrap scrolls history too, but extends the same logical line.
            let prompt = oldText.utf8.reversed().prefix { $0 != 10 }.reversed()
            let lastLine = newText.utf8.reversed().prefix { $0 != 10 }.reversed()
            return prompt.isEmpty || !lastLine.starts(with: prompt)
        }
        return newText.utf8.starts(with: oldText.utf8)
            && newText.utf8.dropFirst(oldText.utf8.count).contains(10)
    }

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
