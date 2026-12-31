import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension UnifiedPatchView {

    func fileButton(_ file: UnifiedPatch.File, compact: Bool) -> some View {
        let key = FileKey(file)
        return Button {
            show(file: file)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: viewed.contains(key) ? "checkmark" : "doc")
                    .foregroundStyle(Color.awesoMux.accentOnChrome(accent.accent))
                    .accessibilityHidden(true)
                Text(fileName(file))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !compact { Spacer(minLength: 0) }
            }
            .awFont(AwFont.Mono.meta)
            .padding(5)
            .background(
                activeFile == key ? Color.awesoMux.surface.active : Color.clear,
                in: RoundedRectangle(cornerRadius: AwRadius.button)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(file.displayPath ?? String(localized: "Patch"))
        .accessibilityAddTraits(activeFile == key ? .isSelected : [])
        .help(file.displayPath ?? "")
    }

    func patchScroll(compact: Bool, stackedHeader: Bool, numberWidth: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    if patch.files.isEmpty {
                        Text(patch.isTruncated ? "No complete diff lines" : "No changes")
                            .awFont(AwFont.Interface.body)
                            .padding(16)
                    }
                    fileSections(compact: compact, stackedHeader: stackedHeader, numberWidth: numberWidth)
                }
                .scrollTargetLayout()
            }
            .scrollPosition($scrollPosition, anchor: .top)
            .onChange(of: scrollPosition.viewID(type: Target.self)) { _, target in
                top = target
            }
            .onScrollGeometryChange(for: ScrollGeometry.self) {
                $0
            } action: { _, geometry in
                guard geometry.containerSize.height > 0, geometry.contentSize.height > 0 else { return }
                if !restoredOffset, let initialViewport, jumpRequest == nil {
                    guard viewportPresentation == initialViewport.presentation else { return }
                    restoredOffset = true
                    liveOffset.value = initialViewport.offset
                    scrollPosition.scrollTo(y: initialViewport.offset)
                } else {
                    liveOffset.value = max(0, geometry.contentOffset.y + geometry.contentInsets.top)
                }
                reportViewport()
            }
            .defaultScrollAnchor(.top, for: .alignment)
            .accessibilityLabel("Unified diff")
            .onChange(of: navigation, initial: true) { _, target in
                guard let target else { return }
                proxy.scrollTo(target, anchor: target.isLine ? .center : .top)
                navigation = nil
            }
        }
    }

    private func fileSections(compact: Bool, stackedHeader: Bool, numberWidth: CGFloat) -> some View {
        ForEach(visibleFiles) { file in
            let key = FileKey(file)
            Section {
                if !folded.contains(key) {
                    if file.isBinary {
                        detail(String(localized: "Binary file changed"))
                    } else if !file.hasInlinePatch {
                        detail(String(localized: "Inline diff unavailable"))
                    }
                    ForEach(Array(file.metadata.enumerated()), id: \.offset) { _, line in
                        detail(line)
                    }
                    ForEach(file.hunks) { hunk in
                        hunkHeading(hunk)
                            .id(Target(file: key, kind: .hunk(hunk.id)))
                        ForEach(hunk.rows) { row in
                            patchRow(row, file: file, complete: hunk.isComplete, numberWidth: numberWidth)
                                .id(Target(file: key, kind: .line(row.id)))
                        }
                        if !hunk.isComplete { detail(String(localized: "Incomplete hunk")) }
                    }
                }
            } header: {
                fileHeader(file, compact: compact, stacked: stackedHeader)
                    .zIndex(1)
                    .id(Target(file: key, kind: .header))
            }
        }
    }

    private var visibleFiles: [UnifiedPatch.File] {
        guard browserOpen, let key = activeFile,
            let file = patch.files.first(where: { FileKey($0) == key })
        else { return patch.files }
        return [file]
    }

    private func fileHeader(_ file: UnifiedPatch.File, compact: Bool, stacked: Bool) -> some View {
        let key = FileKey(file)
        return Group {
            if stacked {
                VStack(alignment: .leading, spacing: 4) {
                    fileFold(file, key: key, compact: compact)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 6) {
                        fileCounts(file)
                        Spacer(minLength: 0)
                        viewedToggle(key)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    fileFold(file, key: key, compact: compact)
                    fileCounts(file)
                    Spacer(minLength: 0)
                    viewedToggle(key)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        .background(Color.awesoMux.surface.chrome)
        .overlay(alignment: .bottom) { Divider() }
        .contextMenu {
            Button("Copy Diff Text") { copyDiffText(file) }
        }
    }

    private func fileFold(_ file: UnifiedPatch.File, key: FileKey, compact: Bool) -> some View {
        Button {
            if folded.remove(key) == nil { folded.insert(key) }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: folded.contains(key) ? "chevron.right" : "chevron.down")
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(compact ? fileName(file) : file.displayPath ?? String(localized: "Patch"))
                        .awFont(AwFont.Mono.body)
                        .bold()
                    if let prior = file.previousDisplayPath {
                        Text("From \(prior)")
                            .awFont(AwFont.Mono.meta)
                            .foregroundStyle(Color.awesoMux.railText)
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(file.displayPath ?? String(localized: "Patch"))
        .accessibilityValue(folded.contains(key) ? "Collapsed" : "Expanded")
        .accessibilityAddTraits(.isHeader)
        .help(file.displayPath ?? "")
    }

    @ViewBuilder
    private func fileCounts(_ file: UnifiedPatch.File) -> some View {
        if file.addedCount > 0 || file.deletedCount > 0 {
            HStack(spacing: 5) {
                Text("+\(file.addedCount)")
                Text("−\(file.deletedCount)")
            }
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(Color.awesoMux.railText)
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Additions \(file.addedCount), deletions \(file.deletedCount)")
        }
    }

    private func viewedToggle(_ key: FileKey) -> some View {
        Toggle(
            "Viewed",
            isOn: Binding(
                get: { viewed.contains(key) },
                set: { marked in
                    if marked { viewed.insert(key) } else { viewed.remove(key) }
                }
            )
        )
        .toggleStyle(.checkbox)
        .awFont(AwFont.Interface.meta)
        .fixedSize()
    }

    private func hunkHeading(_ hunk: UnifiedPatch.Hunk) -> some View {
        Text(hunk.heading)
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(Color.awesoMux.text)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            .background(Color.awesoMux.blue.opacity(0.14))
            .accessibilityAddTraits(.isHeader)
            .textSelection(.enabled)
    }

    private func detail(_ text: String) -> some View {
        Text(text)
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(Color.awesoMux.railText)
            .textSelection(.enabled)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
