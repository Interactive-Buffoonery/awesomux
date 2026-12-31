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

    @Environment(\.awTextScale) var scale
    @Environment(\.awAccent) var accent
    @Environment(\.colorSchemeContrast) var contrast
    struct Viewport {
        var offset: CGFloat
        var presentation: Presentation
    }

    struct Presentation: Equatable {
        var browserOpen = false
        var activeFile: FileKey?
        var folded = Set<FileKey>()
        var viewed = Set<FileKey>()
    }

    final class ScrollOffset {
        var value: CGFloat = 0
    }

    @State var liveOffset = ScrollOffset()
    @State var browserOpen = false
    @State var activeFile: FileKey?
    @State var folded = Set<FileKey>()
    @State var viewed = Set<FileKey>()
    @State var top: Target?
    @State var scrollPosition = ScrollPosition(idType: Target.self)
    @State var restoredOffset = false
    @AccessibilityFocusState var focusedLine: Target?
    @State var navigation: Target?
    @State var notice: String?
    @State var search = SurfaceSearchState()
    @State var findHost: UnifiedPatchFindResponder?
    @State var matches: [Match] = []

    var signWidth: CGFloat { 21 * scale }
    var rowHeight: CGFloat { 22 * scale }

    var viewportPresentation: Presentation {
        Presentation(browserOpen: browserOpen, activeFile: activeFile, folded: folded, viewed: viewed)
    }

    func reportViewport() {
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
                            .awFont(AwFont.Interface.meta)
                        Spacer()
                        iconButton("xmark", title: String(localized: "Dismiss")) { self.notice = nil }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.awesoMux.surface.chrome)
                }
                if patch.isTruncated {
                    Text("Diff truncated. Some changes are omitted.")
                        .awFont(AwFont.Interface.meta)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color.awesoMux.surface.chrome)
                }
                if browserOpen && !wideBrowser {
                    ScrollView(.horizontal) {
                        HStack(spacing: 3) {
                            ForEach(patch.files) { fileButton($0, compact: true) }
                        }
                        .padding(5)
                    }
                    .background(Color.awesoMux.surface.sidebar)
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
            .background(Color.awesoMux.surface.window)
        }
        .foregroundStyle(Color.awesoMux.text)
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
        .background(Color.awesoMux.surface.chrome)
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
                .foregroundStyle(Color.awesoMux.railText)
                .padding(10)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(fileGroups) { group in
                        if !group.directory.isEmpty {
                            Label(group.directory, systemImage: "folder")
                                .awFont(AwFont.Mono.meta)
                                .foregroundStyle(Color.awesoMux.railText)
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
        .background(Color.awesoMux.surface.sidebar)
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
