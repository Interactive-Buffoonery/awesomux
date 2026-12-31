import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension UnifiedPatchView {
    struct FileKey: Hashable, Sendable {
        let path: Data?
        let unidentifiedID: Int?
        let duplicateSection: UnifiedPatch.File.DuplicateSection?

        init(_ file: UnifiedPatch.File) {
            path = file.path.map { Data($0.utf8) }
            unidentifiedID = file.path == nil ? file.id : nil
            duplicateSection = file.duplicateSection
        }
    }

    enum TargetKind: Hashable, Sendable {
        case header
        case hunk(Int)
        case line(Int)
    }

    struct Target: Hashable, Sendable {
        let file: FileKey
        let kind: TargetKind

        var isLine: Bool {
            if case .line = kind { return true }
            return false
        }
    }

    struct Match: Sendable {
        let target: Target
        let range: NSRange
    }

    struct SearchInput: Equatable {
        let patch: UnifiedPatch
        let needle: String
    }

    func show(file: UnifiedPatch.File) {
        let key = FileKey(file)
        activeFile = key
        folded.remove(key)
        navigation = Target(file: key, kind: .header)
    }

    func reveal(_ location: UnifiedPatch.Location) {
        let matches = patch.files.compactMap { file in file.row(at: location).map { (file, $0) } }
        guard matches.count == 1, let (file, row) = matches.first else {
            notice = String(localized: "That line is unavailable in this comparison.")
            return
        }
        notice = nil
        show(file: file)
        let target = Target(file: FileKey(file), kind: .line(row.id))
        navigation = target
        focusedLine = target
    }

    func restore(from previous: UnifiedPatch) {
        let available = Set(patch.files.map(FileKey.init))
        folded.formIntersection(available)
        // A refresh can edit a file the reader already marked viewed.
        let unchanged = Set(
            patch.files.compactMap { file -> FileKey? in
                let key = FileKey(file)
                guard viewed.contains(key),
                    let before = previous.files.first(where: { FileKey($0) == key }),
                    before.hunks == file.hunks, before.metadata == file.metadata,
                    before.isBinary == file.isBinary, !file.isBinary
                else { return nil }
                return key
            })
        viewed.formIntersection(unchanged)
        if let activeFile, !available.contains(activeFile) { self.activeFile = patch.files.first.map(FileKey.init) }
        guard let top else { return }
        guard let file = patch.files.first(where: { FileKey($0) == top.file }) else {
            notice = String(localized: "The previous file is no longer in this comparison.")
            navigation = patch.files.first.map { Target(file: FileKey($0), kind: .header) }
            return
        }
        let before = previous.files.first(where: { FileKey($0) == top.file })
        if case let .line(id) = top.kind,
            let previousHunk = before?.hunks.first(where: { $0.rows.contains(where: { $0.id == id }) }),
            let previousRow = previousHunk.rows.first(where: { $0.id == id })
        {
            let rows = file.hunks.flatMap(\.rows)
            let side: UnifiedPatch.Side = previousRow.newLine == nil ? .old : .new
            if let location = file.location(for: previousRow, on: side),
                let exact = file.row(at: location), exact.text == previousRow.text, exact.kind == previousRow.kind
            {
                navigation = Target(file: top.file, kind: .line(exact.id))
                return
            }
            let aligned = rows.filter { $0.text == previousRow.text && $0.kind == previousRow.kind }
            if aligned.count == 1, let row = aligned.first {
                navigation = Target(file: top.file, kind: .line(row.id))
                return
            }
            notice = String(localized: "The previous line changed. Showing the file header.")
        }
        navigation = Target(file: top.file, kind: .header)
    }

    func presentSearch() { search.present() }

    func closeSearch() {
        search.hide()
        if let findHost { findHost.window?.makeFirstResponder(findHost) }
    }

    func findMatches() async {
        let needle = search.needle
        guard !needle.isEmpty else {
            matches = []
            search.resetMatches()
            return
        }
        let patch = patch
        let worker = Task.detached(priority: .userInitiated) {
            var result: [Match] = []
            for file in patch.files {
                let key = FileKey(file)
                for hunk in file.hunks {
                    for row in hunk.rows {
                        guard !Task.isCancelled else { return [] as [Match] }
                        let text = row.text as NSString
                        let target = Target(file: key, kind: .line(row.id))
                        var offset = 0
                        while offset < text.length {
                            let found = text.range(
                                of: needle, options: .caseInsensitive,
                                range: NSRange(location: offset, length: text.length - offset)
                            )
                            guard found.location != NSNotFound, found.length > 0 else { break }
                            result.append(Match(target: target, range: found))
                            offset = NSMaxRange(found)
                        }
                    }
                }
            }
            return result
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled, search.isPresented, search.needle == needle else { return }
        let previouslySelected = search.selected.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
        matches = result
        search.updateTotal(result.count)
        if let previouslySelected,
            let index = result.firstIndex(where: { $0.target == previouslySelected.target && $0.range == previouslySelected.range })
        {
            search.updateSelected(index)
        } else if previouslySelected != nil {
            search.updateSelected(-1)
        } else {
            navigateSearch(.next)
        }
    }

    func navigateSearch(_ direction: SurfaceSearchNavigationDirection) {
        guard !matches.isEmpty else { return }
        let index =
            switch direction {
            case .next: ((search.selected ?? -1) + 1) % matches.count
            case .previous: ((search.selected ?? 0) - 1 + matches.count) % matches.count
            }
        let target = matches[index].target
        search.updateSelected(index)
        folded.remove(target.file)
        activeFile = target.file
        navigation = target
    }

    func highlight(_ text: String, match: Match?) -> AttributedString {
        var attributed = AttributedString(text)
        guard let match, let range = Range(match.range, in: text),
            let lower = AttributedString.Index(range.lowerBound, within: attributed),
            let upper = AttributedString.Index(range.upperBound, within: attributed)
        else { return attributed }
        attributed[lower..<upper].backgroundColor = Color.awesoMux.accent(accent.accent).opacity(0.14)
        attributed[lower..<upper].underlineStyle = Text.LineStyle(pattern: .solid)
        return attributed
    }

    func copyDiffText(_ file: UnifiedPatch.File) {
        var text =
            file.hunks.isEmpty
            ? file.metadata.joined(separator: "\n")
            : ""
        for hunk in file.hunks {
            text += hunk.heading + "\n"
            for row in hunk.rows {
                switch row.kind {
                case .context: text += " " + row.text
                case .addition: text += "+" + row.text
                case .deletion: text += "-" + row.text
                case .noNewline: text += "\\ No newline at end of file"
                }
                text += "\n"
            }
        }
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
