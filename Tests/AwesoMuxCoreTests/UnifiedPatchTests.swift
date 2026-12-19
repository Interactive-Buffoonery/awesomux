import Foundation
import Testing

@testable import AwesoMuxCore

struct UnifiedPatchTests {
    @Test func malformedHunkCannotRenameTheFileOrHideTheNextFile() throws {
        let input = """
            diff --git a/original b/original
            @@ broken @@
            --- a/other
            +++ b/other
            diff --git a/next b/next
            @@ -1 +1 @@
            -old
            +new
            """
        let patch = UnifiedPatch(data: Data(input.utf8))
        #expect(patch.files.map(\.path) == ["original", "next"])
        #expect(patch.files.first?.oldPath == "original")
        #expect(patch.files.last?.hunks.first?.isComplete == true)
    }

    @Test func providerDiffKeepsRenameSidesAndFlagsAnIncompleteHunk() throws {
        let input = """
            --- a/other
            +++ b/other
            @@ -42 +51 @@
            -old
            +new
            @@ -90,2 +94,2 @@
            -before
            +after
            """
        let patch = UnifiedPatch(
            providerFiles: [.init(path: "next.swift", previousPath: "original.swift", patch: input)],
            isTruncated: false
        )
        let file = try #require(patch.files.first)
        #expect(file.hunks.map(\.isComplete) == [true, false])
        let removed = try #require(file.hunks.first?.rows.first)
        let added = try #require(file.hunks.first?.rows.last)
        #expect(file.location(for: removed, on: .old) == .init(path: "original.swift", side: .old, line: 42))
        #expect(file.location(for: added, on: .new) == .init(path: "next.swift", side: .new, line: 51))
        #expect(file.location(for: removed, on: .new) == nil)
    }
}
