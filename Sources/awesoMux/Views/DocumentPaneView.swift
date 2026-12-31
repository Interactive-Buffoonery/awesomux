import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI
import os

// MARK: - TranscriptReloadSelectionDeferral

struct TranscriptReloadSelectionDeferral {
    private(set) var hasPendingReload = false

    /// Repeated source replacements that cannot preserve the selected
    /// characters collapse into one pending catch-up.
    mutating func deferReload() {
        hasPendingReload = true
    }

    /// Avoids repeating cache reads and renders after an incompatible source
    /// replacement has already been deferred for the current selection.
    mutating func shouldStartWatcherReload(hasSelection: Bool) -> Bool {
        guard hasPendingReload else { return true }
        guard !hasSelection else { return false }
        hasPendingReload = false
        return true
    }

    /// Consumes the one pending catch-up when selection becomes empty.
    mutating func resumeAfterSelectionChange(hasSelection: Bool) -> Bool {
        guard !hasSelection, hasPendingReload else { return false }
        hasPendingReload = false
        return true
    }
}

// MARK: - DocumentPaneView

struct DocumentPaneView: View {
    struct ReloadTaskID: Equatable {
        let fileURL: URL
        let generation: Int
    }

    struct ReloadSource {
        let generation: Int
        let snapshot: MarkdownDocumentSnapshot
    }

    /// The most recently shown comment popover, read by `DocumentComposeGuard`
    /// so agent-driven opens don't steal the selection out from under a typed
    /// draft (INT-748). Weak + single slot: only the selected tab's view is
    /// mounted and popover presentation always closes the previous one, so at
    /// most one document popover exists at a time in this single-window app.
    @MainActor weak static var activeCommentPopover: NSPopover?
    // Internal (not private) so DocumentRevisionMonitor's background watchers
    // share the same self-write suppression the mounted pane records into.
    @MainActor static var selfWriteRegistry = MarkdownSelfWriteRegistry()

    let pane: DocumentPane
    var onTextViewAvailable: ((NSTextView) -> Void)?
    /// Drops a pending keyboard/VoiceOver handoff when this tab has no text
    /// view to receive it (rejected or unreadable load).
    var onDocumentUnavailable: (() -> Void)?
    /// Reports the document's comment count on every (re)load so the send bar can
    /// surface the all-comments-resolved notice on the `> 0 -> 0` transition
    /// (INT-683). Defaulted so existing call sites and previews stay unchanged.
    var onCommentCountChanged: (Int) -> Void = { _ in }
    /// Reports every completed (re)load so the tab strip's session-memory can
    /// seed the next remount of this tab without a spinner flash.
    var onRenderCompleted: ((DocumentTabMemory.Render) -> Void)?
    /// Opens a clicked document link as a tab inheriting THIS tab's terminal
    /// association. When nil, document links fall back to the
    /// static `GhosttyRuntime.openDocumentHandler` path.
    var onOpenDocumentLink: ((URL) -> Void)?
    /// Reports external file edits so the parent chrome can surface a transient
    /// plan-revised indicator without tying UI state to reload logic.
    var onRevision: (LineDiffCount.ExternalEdit) -> Void = { _ in }
    /// Produces the provider handoff state for annotation popovers on demand.
    /// Invoked only when a comment popover is about to open: the projection
    /// issues a live foreground probe, so it must not run per render. Nil
    /// (callers that never pass a provider) keeps the section hidden.
    var annotationHandoffProvider: (() -> AnnotationHandoffPresentation)?
    /// Opens the existing composer with the clicked annotation prioritized.
    /// The rendered document supplies its current open-id projection so the
    /// handoff does not depend on session-memory timing.
    var onSendAnnotation: (String, [String]) -> Void = { _, _ in }
    struct AnnotationDraft {
        let span: Range<Int>
        let selection: NSRange?
        let document: RenderedDocument
        let snapshot: MarkdownDocumentSnapshot
        let editor: ComposeCommentPopover.Draft
    }

    var onRegisterAnnotationDraftCapture: ((@escaping @MainActor () -> AnnotationDraft?) -> Void)?
    var takeAnnotationDraft: (() -> AnnotationDraft?)?
    @State var annotationDraft: AnnotationDraft?

    /// Surfaces the coordinator's scroll-anchor capture to the group view so it
    /// can snapshot the outgoing tab's position on a tab switch.
    var onRegisterScrollAnchorCapture: ((@escaping @MainActor () -> Int?, @escaping @MainActor (Int) -> Bool) -> Void)?
    /// Collapsed branch-diff section keys, owned by the group's tab memory.
    /// The index itself is NOT an input: this view owns it (`localSectionIndex`),
    /// computed from the document it actually renders, so a group-held index
    /// that lags a render can never shadow the current one.
    var collapsedSections: Set<String> = []
    var onSectionToggled: ((String) -> Void)?
    /// Saves Copy Mode in the parent tab memory so tab and Files round trips
    /// preserve the user's explicit mode choice.
    var onCopyModeChanged: (Bool) -> Void

    /// Terminal background propagated by TerminalPaneView so the highlight
    /// contrast is measured against the actual painted surface, not the app chrome.
    @Environment(\.terminalBackgroundColor) var terminalBackgroundColor

    @State var loadResult: DocumentLoader.LoadResult?
    @State var renderedDoc: RenderedDocument?
    /// Drives fold state; declared here since it comes from
    /// the same render pass as `renderedDoc`. `nil` on branch-changes tabs
    /// whose load rejected or errored, and always nil off that pane kind.
    @State var localSectionIndex: BranchDiffSectionIndex?
    /// True while the file on disk is over the size cap and the last whole
    /// render is being held on screen behind `DocumentOversizeBanner`.
    ///
    /// Seeded at init from `DocumentOversizePolicy.oversizePaths` and written
    /// back by the load task, so it survives a remount. That matters for the
    /// settle window, which is only reachable while this is true: a tab switch
    /// during a non-atomic rewrite would otherwise remount into a banner-free
    /// state and apply — and cache — the writer's half-finished prefix.
    @State var showsOversizeBanner: Bool
    /// The banner established by the last failed refresh of a remote snapshot.
    /// Deliberately separate from `showsOversizeBanner`, not a
    /// second way to set it: the load task clears that one on every successful
    /// local read, and this pane's local cache file always reads fine — it is
    /// only written when the payload fits. Sharing one flag would have the
    /// first reload erase the banner.
    @State var remoteStaleBannerKind: DocumentOversizeBanner.Kind?
    @State var selectedSourceSpan: Range<Int>?
    // INT-580 annotation surface state is per-pane and deliberately unpersisted.
    @State var hideResolved = false
    /// A copy-friendly presentation for documents whose review is complete.
    /// Text remains selectable, but resolved markup and comment creation are
    /// suppressed until the user returns to Review Mode.
    @State var isCopyMode = false
    /// The render the document-note sheet was opened against. Captured at open
    /// (like the popovers capture `doc`): the sheet edits against this
    /// snapshot, so an external change trips the stale-source guard instead of
    /// refreshed closures silently accepting a stale draft. Non-nil = shown.
    @State var documentNoteSheetDoc: RenderedDocument?
    @State var documentNoteSheetSnapshot: MarkdownDocumentSnapshot?
    @State var reloadGeneration: Int = 0
    @State var reloadSource: ReloadSource?
    @State var reloadCompletion = DocumentReloadCompletion()
    @State var renderTask: Task<(DocumentLoader.LoadResult, RenderedDocument?)?, Never>?

    @State var nsPopover: NSPopover?
    @State var markdownNSTextView: NSTextView?
    @State var documentSearch = DocumentSearch()

    @State var watcher: DocumentFileWatcher?
    @State var watcherReloadTask: Task<Void, Never>?
    @State var watcherReloadGeneration = 0
    @State var transcriptReloadSelectionDeferral = TranscriptReloadSelectionDeferral()
    // Written during MarkdownTextView's update pass — safe ONLY while no
    // `body` ever reads it; keep reads inside event closures.
    @State var scrollAnchorCapture: (@MainActor () -> Int?)?
    @State var pendingScrollAnchor: Int?
    @State var fragmentLandingGeneration = 0
    /// Latches the one live-refresh announcement this mount is allowed (#494).
    /// `@State` behind the parent's remount identity (file URL for local tabs;
    /// stable tab id for remote snapshots — see `DocumentPaneContentIdentity`)
    /// gives it exactly the lifetime the rule needs: it resets on a remount and
    /// on a transcript-identity change (the cache slot is keyed by agent kind
    /// and session id, so a different session is a different path), and it does
    /// NOT reset on a window-activation flip, which restarts the refresh loop
    /// but is not a new document to warn the reader about.
    @State var announcedLiveTranscriptRefresh = false

    /// `cachedRender` seeds `loadResult`/`renderedDoc` so a tab the user
    /// switches back to shows its content immediately instead of a spinner —
    /// the load task still re-reads the file (the watcher was off while the tab
    /// was hidden) and swaps in any changes. A successful cached seed has empty
    /// blocks and no file snapshot; `renderedDoc` paints immediately while
    /// snapshot-dependent edits wait for that reload. `initialScrollAnchor`
    /// seeds `pendingScrollAnchor` so the first render restores the tab's last
    /// scroll position; it's a `State` seed (not a fallback read on every pass)
    /// so the reset paths that clear the pending anchor stay authoritative.
    @MainActor
    init(
        pane: DocumentPane,
        onTextViewAvailable: ((NSTextView) -> Void)? = nil,
        onDocumentUnavailable: (() -> Void)? = nil,
        cachedRender: DocumentTabMemory.Render? = nil,
        initialScrollAnchor: Int? = nil,
        initialCopyMode: Bool = false,
        onCopyModeChanged: @escaping (Bool) -> Void = { _ in },
        onCommentCountChanged: @escaping (Int) -> Void = { _ in },
        onRenderCompleted: ((DocumentTabMemory.Render) -> Void)? = nil,
        onOpenDocumentLink: ((URL) -> Void)? = nil,
        onRevision: @escaping (LineDiffCount.ExternalEdit) -> Void = { _ in },
        annotationHandoffProvider: (() -> AnnotationHandoffPresentation)? = nil,
        onSendAnnotation: @escaping (String, [String]) -> Void = { _, _ in },
        onRegisterScrollAnchorCapture:
            ((@escaping @MainActor () -> Int?, @escaping @MainActor (Int) -> Bool) -> Void)? = nil,
        onRegisterAnnotationDraftCapture: ((@escaping @MainActor () -> AnnotationDraft?) -> Void)? = nil,
        takeAnnotationDraft: (() -> AnnotationDraft?)? = nil,
        collapsedSections: Set<String> = [],
        onSectionToggled: ((String) -> Void)? = nil
    ) {
        self.pane = pane
        self.onTextViewAvailable = onTextViewAvailable
        self.onDocumentUnavailable = onDocumentUnavailable
        self.onCommentCountChanged = onCommentCountChanged
        self.onRenderCompleted = onRenderCompleted
        self.onOpenDocumentLink = onOpenDocumentLink
        self.onRevision = onRevision
        self.annotationHandoffProvider = annotationHandoffProvider
        self.onSendAnnotation = onSendAnnotation
        self.onRegisterScrollAnchorCapture = onRegisterScrollAnchorCapture
        self.onRegisterAnnotationDraftCapture = onRegisterAnnotationDraftCapture
        self.takeAnnotationDraft = takeAnnotationDraft
        self.collapsedSections = collapsedSections
        self.onSectionToggled = onSectionToggled
        self.onCopyModeChanged = onCopyModeChanged
        _loadResult = State(initialValue: cachedRender?.loadResult)
        _renderedDoc = State(initialValue: cachedRender?.renderedDoc)
        _localSectionIndex = State(initialValue: cachedRender?.sectionIndex)
        _pendingScrollAnchor = State(initialValue: initialScrollAnchor)
        _isCopyMode = State(initialValue: initialCopyMode)
        _showsOversizeBanner = State(
            initialValue: DocumentOversizePolicy.isOversize(
                path: pane.fileURL.standardizedFileURL.path))
        _remoteStaleBannerKind = State(
            initialValue: RemoteSnapshotStalePolicy.bannerKind(
                path: pane.fileURL.standardizedFileURL.path))
    }

    // MARK: - Derived

    var highlightColor: NSColor {
        HighlightContrast.color(forTerminalBackground: NSColor(terminalBackgroundColor))
    }

    var markdownTextColor: NSColor {
        MarkdownAttributedStringBuilder.textColor(forTerminalBackground: NSColor(terminalBackgroundColor))
    }

    /// The snapshot the annotation surface may commit against.
    ///
    /// While the oversize banner is up, the retained `.loaded` result
    /// describes bytes the disk no longer has. Withholding the snapshot here
    /// is the single chokepoint that takes the whole surface read-only:
    /// `annotationsInteractive`, the pill and selection handlers, the context
    /// menu, the annotation bar, and the note sheet all already gate on a
    /// non-nil snapshot. Leaving them live would make every save commit
    /// against a stale observation, conflict, reload, land back on the size
    /// rejection, and invite the user to try again — forever.
    ///
    /// Static and pure so the rule is checkable without hosting the view.
    static func editableSnapshot(
        _ snapshot: MarkdownDocumentSnapshot?,
        isBannerShowing: Bool
    ) -> MarkdownDocumentSnapshot? {
        isBannerShowing ? nil : snapshot
    }

    /// Report the first render and clear cached content on errors. Match
    /// DocumentLoader's byte comparison on reload. Swift string equality
    /// treats NFC and NFD as equal, so it could leave a rebuilt document
    /// out of the tab cache and restore stale content on every remount.
    /// The scan is bounded by `DocumentURLValidator.maxFileSizeBytes`.
    static func sourceChanged(_ doc: RenderedDocument?, _ priorDoc: RenderedDocument?) -> Bool {
        switch (doc?.source, priorDoc?.source) {
        case let (source?, priorSource?):
            return !source.utf8.elementsEqual(priorSource.utf8)
        default:
            return true
        }
    }

    var currentSnapshot: MarkdownDocumentSnapshot? {
        guard case let .loaded(_, snapshot) = loadResult else { return nil }
        return snapshot
    }

    var isShowingReadError: Bool {
        guard case .readError? = loadResult else { return false }
        return true
    }

    /// Whether a remote-snapshot cache change must force a reload.
    ///
    /// A fetch rewrites the cache file in place, but this pane's vnode watcher
    /// gives up if the file was missing when the pane mounted (it retries
    /// briefly, then stops), so a same-path rewrite can land under a pane stuck
    /// on a read error with no watcher signal. `change.kind == nil` is a fresh
    /// or failure document — content now exists at this path — so a read-error
    /// pane reloads to replace the error page. A loaded pane already reloads
    /// through the watcher, so it is left alone to avoid a duplicate rebuild.
    /// Static and pure so the rule is testable without hosting the view.
    static func shouldReloadRemoteSnapshotCache(
        kind: DocumentOversizeBanner.Kind?,
        isShowingReadError: Bool
    ) -> Bool {
        kind == nil && isShowingReadError
    }
}
