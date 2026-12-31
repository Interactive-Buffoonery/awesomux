import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct UnifiedPatchView: View {
    struct JumpRequest: Equatable {
        let location: UnifiedPatch.Location
        let id: UUID

        init(location: UnifiedPatch.Location, id: UUID = UUID()) {
            self.location = location
            self.id = id
        }
    }

    let patch: UnifiedPatch
    var publishedHead: String?
    var jumpRequest: JumpRequest?
    var findRequest = 0
    var onReviewLine: ((String, UnifiedPatch.Location) -> Void)?
    var onFocusableView: ((UnifiedPatchFindResponder) -> Void)?
    var initialViewport: Viewport?
    var onViewportChanged: ((Viewport) -> Void)?
    var toolbarLeading: AnyView?
    var toolbarTrailing: AnyView?
    var footerStatus: Date?

    @Environment(\.awTextScale) private var scale
    @Environment(\.awAccent) private var accent
    @Environment(\.colorSchemeContrast) private var contrast
    struct Viewport {
        var offset: CGFloat
        fileprivate var presentation: Presentation
    }

    fileprivate struct Presentation: Equatable {
        var browserOpen = false
        var activeFile: FileKey?
        var folded = Set<FileKey>()
        var viewed = Set<FileKey>()
    }

    private final class ScrollOffset {
        var value: CGFloat = 0
    }

    @State private var liveOffset = ScrollOffset()
    @State private var browserOpen = false
    @State private var activeFile: FileKey?
    @State private var folded = Set<FileKey>()
    @State private var viewed = Set<FileKey>()
    @State private var top: Target?
    @State private var scrollPosition = ScrollPosition(idType: Target.self)
    @State private var restoredOffset = false
    @AccessibilityFocusState private var focusedLine: Target?
    @State private var navigation: Target?
    @State private var notice: String?
    @State private var search = SurfaceSearchState()
    @State private var findHost: UnifiedPatchFindResponder?
    @State private var matches: [Match] = []

    private var signWidth: CGFloat { 21 * scale }
    private var rowHeight: CGFloat { 22 * scale }

    private var viewportPresentation: Presentation {
        Presentation(browserOpen: browserOpen, activeFile: activeFile, folded: folded, viewed: viewed)
    }

    private func reportViewport() {
        onViewportChanged?(Viewport(offset: liveOffset.value, presentation: viewportPresentation))
    }

    var body: some View {
        GeometryReader { geometry in
            let largestLine = patch.files.map(\.largestLineNumber).max() ?? 0
            let numberWidth = max(26, CGFloat(String(largestLine).count) * 7 * scale + 9)
            let wideBrowser = browserOpen && geometry.size.width >= 560 * scale
            let compactControls = geometry.size.width < 280 * scale
            VStack(spacing: 0) {
                controls(compact: compactControls)
                // Read the asynchronously installed host even while Find is closed.
                if let findHost, search.isPresented {
                    PaneSearchBar(
                        contentView: findHost,
                        searchState: search,
                        updateNeedle: { _ in
                            matches = []
                            search.resetMatches()
                        },
                        navigate: navigateSearch,
                        close: closeSearch,
                        fieldFocusChanged: { focused in
                            findHost.fieldFocusChanged(focused)
                        },
                        compact: compactControls
                    )
                    .padding(6)
                }
                if let notice {
                    HStack {
                        Text(notice)
                            .awFont(AwFont.UI.meta)
                        Spacer()
                        iconButton("xmark", title: String(localized: "Dismiss")) { self.notice = nil }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.aw.surface.chrome)
                }
                if patch.isTruncated {
                    Text("Diff truncated. Some changes are omitted.")
                        .awFont(AwFont.UI.meta)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color.aw.surface.chrome)
                }
                if browserOpen && !wideBrowser {
                    ScrollView(.horizontal) {
                        HStack(spacing: 3) {
                            ForEach(patch.files) { fileButton($0, compact: true) }
                        }
                        .padding(5)
                    }
                    .background(Color.aw.surface.sidebar)
                    Divider()
                }
                HStack(spacing: 0) {
                    if wideBrowser {
                        fileBrowser
                        Divider()
                    }
                    patchScroll(
                        compact: geometry.size.width < 420 * scale,
                        stackedHeader: compactControls,
                        numberWidth: numberWidth
                    )
                }
                Divider()
                footer(compact: compactControls)
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .background {
                UnifiedPatchFindHost(view: $findHost, present: presentSearch, onFocusableView: onFocusableView)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
            .background(Color.aw.surface.window)
        }
        .foregroundStyle(Color.aw.text)
        .focusedValue(\.unifiedPatchFind, presentSearch)
        .onAppear {
            guard !restoredOffset, jumpRequest == nil, let initial = initialViewport?.presentation else { return }
            browserOpen = initial.browserOpen
            activeFile = initial.activeFile
            folded = initial.folded
            viewed = initial.viewed
        }
        .onChange(of: viewportPresentation) {
            if restoredOffset || initialViewport == nil { reportViewport() }
        }
        .onChange(of: findRequest) { _, _ in presentSearch() }
        .onChange(of: jumpRequest, initial: true) { _, request in
            guard let request else { return }
            restoredOffset = true
            reveal(request.location)
        }
        .onChange(of: patch) { previous, _ in restore(from: previous) }
        .onChange(of: publishedHead) { _, _ in viewed = [] }
        .task(id: SearchInput(patch: patch, needle: search.needle)) {
            await findMatches()
        }
    }

    private func controls(compact: Bool) -> some View {
        Group {
            if compact, let toolbarLeading {
                VStack(alignment: .leading, spacing: 5) {
                    toolbarLeading
                    HStack(spacing: 6) { patchActions }
                }
            } else {
                HStack(spacing: 6) {
                    toolbarLeading
                    Spacer(minLength: 0)
                    patchActions
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
        .background(Color.aw.surface.chrome)
    }

    @ViewBuilder
    private var patchActions: some View {
        iconButton("sidebar.left", title: browserOpen ? String(localized: "Hide file browser") : String(localized: "Show file browser")) {
            if !browserOpen { activeFile = top?.file ?? activeFile ?? patch.files.first.map(FileKey.init) }
            let preserve = top
            browserOpen.toggle()
            navigation = preserve
        }
        iconButton("magnifyingglass", title: String(localized: "Find")) { presentSearch() }
        toolbarTrailing
    }

    private var fileBrowser: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Files")
                .awFont(AwFont.Mono.kicker)
                .foregroundStyle(Color.aw.railText)
                .padding(10)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(fileGroups) { group in
                        if !group.directory.isEmpty {
                            Label(group.directory, systemImage: "folder")
                                .awFont(AwFont.Mono.meta)
                                .foregroundStyle(Color.aw.railText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.horizontal, 5)
                        }
                        ForEach(group.files) { fileButton($0, compact: false) }
                    }
                }
                .padding(5)
            }
        }
        .frame(width: 164 * scale)
        .background(Color.aw.surface.sidebar)
    }

    private struct FileGroup: Identifiable {
        let directory: String
        let files: [UnifiedPatch.File]
        var id: String { directory }
    }

    private var fileGroups: [FileGroup] {
        let groups = Dictionary(grouping: patch.files) {
            String(($0.displayPath ?? "").split(separator: "/").dropLast().joined(separator: "/"))
        }
        return groups.keys.sorted().map { FileGroup(directory: $0, files: groups[$0] ?? []) }
    }
}

extension UnifiedPatchView {

    private func fileButton(_ file: UnifiedPatch.File, compact: Bool) -> some View {
        let key = FileKey(file)
        return Button {
            show(file: file)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: viewed.contains(key) ? "checkmark" : "doc")
                    .foregroundStyle(Color.aw.accentOnChrome(accent.accent))
                    .accessibilityHidden(true)
                Text(fileName(file))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !compact { Spacer(minLength: 0) }
            }
            .awFont(AwFont.Mono.meta)
            .padding(5)
            .background(
                activeFile == key ? Color.aw.surface.active : Color.clear,
                in: RoundedRectangle(cornerRadius: AwRadius.button)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(file.displayPath ?? String(localized: "Patch"))
        .accessibilityAddTraits(activeFile == key ? .isSelected : [])
        .help(file.displayPath ?? "")
    }

    private func patchScroll(compact: Bool, stackedHeader: Bool, numberWidth: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    if patch.files.isEmpty {
                        Text(patch.isTruncated ? "No complete diff lines" : "No changes")
                            .awFont(AwFont.UI.body)
                            .padding(16)
                    }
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
        .background(Color.aw.surface.chrome)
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
                            .foregroundStyle(Color.aw.railText)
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
            .foregroundStyle(Color.aw.railText)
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
        .awFont(AwFont.UI.meta)
        .fixedSize()
    }

    private func hunkHeading(_ hunk: UnifiedPatch.Hunk) -> some View {
        Text(hunk.heading)
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(Color.aw.text)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            .background(Color.aw.blue.opacity(0.14))
            .accessibilityAddTraits(.isHeader)
            .textSelection(.enabled)
    }

    private func detail(_ text: String) -> some View {
        Text(text)
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(Color.aw.railText)
            .textSelection(.enabled)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension UnifiedPatchView {

    private func patchRow(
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
            case .addition: Color.aw.green
            case .deletion: Color.aw.red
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
                Rectangle().fill(Color.aw.border2).frame(width: contrast == .increased ? 1 : 0.5)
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

    private func footer(compact: Bool) -> some View {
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
        .awFont(AwFont.UI.label)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        .background(Color.aw.surface.chrome)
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
                .foregroundStyle(Color.aw.railText)
                .accessibilityLabel("Updated \(footerStatus.formatted(.relative(presentation: .named)))")
            }
        }
    }

    private var viewedCount: some View {
        Text("\(viewed.count)/\(patch.files.count) viewed")
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(Color.aw.railText)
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

    private func fileName(_ file: UnifiedPatch.File) -> String {
        file.displayPath?.split(separator: "/").last.map(String.init) ?? String(localized: "Patch")
    }

    private func iconButton(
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

private extension UnifiedPatchView {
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

    struct Target: Hashable, Sendable {
        enum Kind: Hashable, Sendable {
            case header
            case hunk(Int)
            case line(Int)
        }

        let file: FileKey
        let kind: Kind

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
        attributed[lower..<upper].backgroundColor = Color.aw.accent(accent.accent).opacity(0.14)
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

private struct UnifiedPatchFindKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var unifiedPatchFind: (() -> Void)? {
        get { self[UnifiedPatchFindKey.self] }
        set { self[UnifiedPatchFindKey.self] = newValue }
    }
}

@MainActor
final class UnifiedPatchFindResponder: NSView {
    private static weak var fieldOwner: UnifiedPatchFindResponder?
    var present: (() -> Void)?
    var onWindowAttachment: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onWindowAttachment?() }
    }

    func fieldFocusChanged(_ focused: Bool) {
        if focused { Self.fieldOwner = self } else if Self.fieldOwner === self { Self.fieldOwner = nil }
    }

    static func focused(in window: NSWindow?) -> UnifiedPatchFindResponder? {
        guard let window else { return nil }
        if let reader = window.firstResponder as? UnifiedPatchFindResponder { return reader }
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, fieldOwner?.window === window {
            return fieldOwner
        }
        return nil
    }
}

private struct UnifiedPatchFindHost: NSViewRepresentable {
    @Binding var view: UnifiedPatchFindResponder?
    let present: () -> Void
    let onFocusableView: ((UnifiedPatchFindResponder) -> Void)?

    func makeNSView(context: Context) -> UnifiedPatchFindResponder {
        let host = UnifiedPatchFindResponder()
        Task { @MainActor in
            view = host
            onFocusableView?(host)
        }
        return host
    }

    func updateNSView(_ nsView: UnifiedPatchFindResponder, context: Context) {
        nsView.present = present
    }
}
