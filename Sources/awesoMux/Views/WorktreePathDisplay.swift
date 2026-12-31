/// Trailing-component path condensing for the row list, kept separate from
/// SwiftUI so it's directly unit-testable.
enum WorktreePathDisplay {
    static func condensed(_ path: String, keepingTrailingComponents count: Int = 2) -> String {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard components.count > count else { return path }
        return "…/" + components.suffix(count).joined(separator: "/")
    }
}
