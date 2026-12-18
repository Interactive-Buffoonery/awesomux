enum MarkdownBackticks {
    static func fence(for body: String) -> String {
        delimiter(for: body, minimum: 3)
    }

    static func inlineDelimiter(for content: String) -> String {
        delimiter(for: content, minimum: 1)
    }

    // Count every run, even mid-line, so untrusted text cannot close its own code block or span.
    private static func delimiter(for text: String, minimum: Int) -> String {
        var longest = 0
        var current = 0
        for byte in text.utf8 {
            if byte == UInt8(ascii: "`") {
                current += 1
                longest = max(longest, current)
            } else {
                current = 0
            }
        }
        return String(repeating: "`", count: max(minimum, longest + 1))
    }
}
