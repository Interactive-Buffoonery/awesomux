import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension UnifiedPatchView {

    func patchRow(
        _ row: UnifiedPatch.Row, file: UnifiedPatch.File, complete: Bool, numberWidth: CGFloat
    ) -> some View {
        let sign =
            switch row.kind {
            case .addition: "+"
            case .deletion: "−"
            default: " "
            }
        let ink: Color =
            switch row.kind {
            case .addition: Color.awesoMux.green
            case .deletion: Color.awesoMux.red
            default: Color.clear
            }
        let target = Target(file: FileKey(file), kind: .line(row.id))
        let selected = search.selected.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
        let text = row.kind == .noNewline ? String(localized: "No newline at end of file") : row.text
        return HStack(alignment: .top, spacing: 0) {
            gutter(row, file: file, side: .old, complete: complete, numberWidth: numberWidth)
            gutter(row, file: file, side: .new, complete: complete, numberWidth: numberWidth)
            Text(sign)
                .awFont(AwFont.Mono.body)
                .bold()
                .frame(width: signWidth)
                .frame(minHeight: rowHeight)
                .accessibilityHidden(true)
            Text(highlight(text, match: selected?.target == target ? selected : nil))
                .awFont(AwFont.Mono.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 2 * scale)
                .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
                .padding(.trailing, 6)
                .accessibilityLabel(rowLabel(row, text: text))
                .accessibilityFocused($focusedLine, equals: target)
        }
        .background(ink.opacity(0.14))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(ink)
                .frame(width: contrast == .increased ? 3 : 2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func gutter(
        _ row: UnifiedPatch.Row, file: UnifiedPatch.File, side: UnifiedPatch.Side, complete: Bool, numberWidth: CGFloat
    ) -> some View {
        let value = side == .old ? row.oldLine : row.newLine
        let label = side == .old ? String(localized: "Old line") : String(localized: "New line")
        let display = Text(value.map { String($0) } ?? "")
            .awFont(AwFont.Mono.meta)
            .frame(width: numberWidth, alignment: .trailing)
            .frame(minHeight: rowHeight)
            .padding(.trailing, 4)
            .overlay(alignment: .trailing) {
                Rectangle().fill(Color.awesoMux.border2).frame(width: contrast == .increased ? 1 : 0.5)
                    .accessibilityHidden(true)
            }
        return Group {
            if complete, side != .old || row.kind == .deletion,
                let head = publishedHead, let onReviewLine, let location = file.location(for: row, on: side)
            {
                Button {
                    onReviewLine(head, location)
                } label: {
                    display
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Review \(label) \(location.line)")
                .help(String(localized: "Review \(label) \(location.line)"))
            } else {
                display.accessibilityHidden(true)
            }
        }
    }

    func footer(compact: Bool) -> some View {
        Group {
            if compact {
                VStack(alignment: .leading, spacing: 4) {
                    updatedTime
                    HStack(spacing: 6) {
                        viewedCount
                        Spacer(minLength: 0)
                        footerAction(compact: true)
                    }
                }
                .padding(.vertical, 5)
            } else {
                HStack(spacing: 8) {
                    updatedTime
                    viewedCount
                    Spacer(minLength: 0)
                    footerAction(compact: false)
                }
            }
        }
        .buttonStyle(.plain)
        .awFont(AwFont.Interface.label)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        .background(Color.awesoMux.surface.chrome)
    }

    @ViewBuilder
    private var updatedTime: some View {
        if let footerStatus {
            TimelineView(.periodic(from: footerStatus, by: 60)) { _ in
                HStack(spacing: 4) {
                    Image(systemName: "clock").accessibilityHidden(true)
                    Text(footerStatus, style: .relative)
                        .lineLimit(1)
                }
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.railText)
                .accessibilityLabel("Updated \(footerStatus.formatted(.relative(presentation: .named)))")
            }
        }
    }

    private var viewedCount: some View {
        Text("\(viewed.count)/\(patch.files.count) viewed")
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(Color.awesoMux.railText)
            .lineLimit(1)
    }

    @ViewBuilder
    private func footerAction(compact: Bool) -> some View {
        if browserOpen {
            footerButton(String(localized: "Next file"), icon: "chevron.right", compact: compact) {
                guard let nextFile else { return }
                show(file: nextFile)
            }
            .disabled(nextFile == nil)
        } else {
            let collapsed = !patch.files.isEmpty && patch.files.allSatisfy { folded.contains(FileKey($0)) }
            footerButton(
                collapsed ? String(localized: "Expand all") : String(localized: "Collapse all"),
                icon: collapsed ? "chevron.down.2" : "chevron.up.2",
                compact: compact
            ) {
                folded = collapsed ? [] : Set(patch.files.map(FileKey.init))
                if let key = top?.file { navigation = Target(file: key, kind: .header) }
            }
            .disabled(patch.files.isEmpty)
        }
    }

    @ViewBuilder
    private func footerButton(
        _ title: String, icon: String, compact: Bool, action: @escaping () -> Void
    ) -> some View {
        if compact {
            iconButton(icon, title: title, action: action)
        } else {
            Button(title, action: action)
                .fixedSize()
        }
    }

    private var nextFile: UnifiedPatch.File? {
        guard let index = patch.files.firstIndex(where: { FileKey($0) == activeFile }) else {
            return patch.files.first
        }
        return patch.files.dropFirst(index + 1).first
    }

    func fileName(_ file: UnifiedPatch.File) -> String {
        file.displayPath?.split(separator: "/").last.map(String.init) ?? String(localized: "Patch")
    }

    func iconButton(
        _ symbol: String, title: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .help(Text(title))
    }

    private func rowLabel(_ row: UnifiedPatch.Row, text: String) -> String {
        if let old = row.oldLine, let new = row.newLine {
            return String(localized: "Old line \(old), new line \(new), \(text)")
        }
        if let line = row.oldLine { return String(localized: "Deleted line \(line), \(text)") }
        if let line = row.newLine { return String(localized: "Added line \(line), \(text)") }
        return text
    }
}
