import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI
import os

extension DocumentPaneView {

    // MARK: - Watcher

    func startWatcher() {
        watcher?.stop()
        watcher = DocumentFileWatcher(
            url: pane.fileURL,
            // A transcript's file is rewritten by the live-refresh loop for as
            // long as its agent runs, so this watcher receives writes at the
            // rate that loop renders. A trailing debounce is purely trailing:
            // it would stop updating the tab hardest exactly while the agent is
            // most active. Every other document is a file a human edits, where
            // waiting for the writing to stop is the right rule and today's
            // behaviour is what to keep.
            coalescing: pane.agentTranscriptIdentity == nil ? .debounced : .leadingEdge
        ) { [self] in
            triggerWatcherReload()
        }
        watcher?.start()
    }

    /// What the detached diff half of a watcher reload should work from, or
    /// `nil` for "reload, report nothing".
    ///
    /// A rendered agent transcript is regenerable cache (`isEditable == false`)
    /// that the live-refresh loop rewrites for as long as its session runs. It
    /// holds no user edits, so reporting one would pop the revision pill and
    /// speak "N lines changed" on every refresh. The suppression is a *value*
    /// the caller computes before it reloads rather than an early return, so it
    /// structurally cannot skip the reload that live refresh depends on.
    ///
    /// Static and pure so the rule is checkable without hosting the view.
    static func watcherRevisionContext(
        isAgentTranscript: Bool,
        selfWrite: MarkdownSelfWriteContext?,
        renderedSource: String?
    ) -> (old: String?, isSelfWrite: Bool)? {
        guard !isAgentTranscript else { return nil }
        return (selfWrite?.source ?? renderedSource, selfWrite?.isSelfWrite ?? false)
    }

    /// Whether this reload is the one that tells a VoiceOver user the
    /// transcript is being rewritten under them, latching `alreadyAnnounced`
    /// when it is.
    ///
    /// `watcherRevisionContext` leaves a screen-reader user with no signal at
    /// all that the document they are reading is changing and their position
    /// may move. The answer is one announcement, not a restored per-refresh
    /// one: the fact worth speaking is that this document is live, and it is
    /// true from the first refresh onwards, so repeating it every render would
    /// be the noise the suppression removed. `renderedSource == nil` is the
    /// initial load rather than a refresh, and the tab already announces when
    /// it opens.
    ///
    /// The latch is `inout` rather than a plain condition so the test that
    /// pins "once" exercises the same statement that sets it — a separate
    /// assignment at the call site is where this rule would drift.
    static func consumeLiveTranscriptRefreshAnnouncement(
        isAgentTranscript: Bool,
        alreadyAnnounced: inout Bool,
        renderedSource: String?,
        onDiskSource: String
    ) -> Bool {
        guard isAgentTranscript, !alreadyAnnounced else { return false }
        guard let renderedSource, renderedSource != onDiskSource else { return false }
        alreadyAnnounced = true
        return true
    }

    /// Static and non-private for the same reason as `readErrorMessage`: a test
    /// can assert what the user actually hears.
    static let liveTranscriptRefreshAnnouncement = String(
        localized: "Transcript is updating live.",
        comment:
            "VoiceOver announcement the first time an open agent transcript is rewritten by its running session"
    )

    func triggerWatcherReload() {
        guard
            transcriptReloadSelectionDeferral.shouldStartWatcherReload(
                hasSelection: markdownNSTextView?.selectedRange().length ?? 0 > 0
            )
        else { return }

        watcherReloadTask?.cancel()
        watcherReloadGeneration += 1
        let generation = watcherReloadGeneration
        let landingGeneration = fragmentLandingGeneration
        let anchor = scrollAnchorCapture?()
        let fileURL = pane.fileURL

        watcherReloadTask = Task.detached(priority: .userInitiated) { [self] in
            let onDisk = DocumentLoader.readSnapshot(fileURL)
            guard !Task.isCancelled else { return }

            let context: (old: String?, isSelfWrite: Bool)? = await MainActor.run {
                guard !Task.isCancelled, generation == watcherReloadGeneration else { return nil }
                // `readSnapshot` returns nil for an over-cap file, and going
                // over cap is routine — an agent appending to an open plan
                // file does it. Keep the captured anchor rather than clearing
                // it: the load task retains the mounted render behind the
                // oversize banner, so there is still a live position to hold,
                // and it is where the reader was if the file drops back under.
                // The load task, not this branch, decides which reload result
                // is retained; the anchor is only wasted state when it isn't.
                guard let onDisk, let onDiskSource = onDisk.source else {
                    pendingScrollAnchor =
                        landingGeneration == fragmentLandingGeneration ? anchor : nil
                    triggerReload()
                    watcherReloadTask = nil
                    return nil
                }
                let selfWrite = Self.selfWriteRegistry.context(
                    fileURL: fileURL,
                    onDiskSource: onDiskSource
                )
                // Self-write entries are shared across panes and intentionally
                // not consumed on match: every mounted watcher for this file
                // must be able to suppress the same awesoMux write. The core
                // registry expires entries after a short watcher window, which
                // bounds stale byte-for-byte suppression without breaking pane B.
                // Load-bearing ordering: renderedDoc is still the pre-reload
                // source here; if triggerReload ever mutates it synchronously,
                // this becomes new-vs-new and the revision indicator goes dark.
                // Debounced watcher bursts intentionally diff from the last
                // version the user saw — which is their own just-written
                // source when a self-write and an external edit coalesced.
                let context = Self.watcherRevisionContext(
                    isAgentTranscript: pane.agentTranscriptIdentity != nil,
                    selfWrite: selfWrite,
                    renderedSource: renderedDoc?.source
                )
                // Reads `renderedDoc` for the same reason the line above does,
                // and must stay above `triggerReload`: this is the last point
                // where the pre-reload source is still what the user has seen.
                if Self.consumeLiveTranscriptRefreshAnnouncement(
                    isAgentTranscript: pane.agentTranscriptIdentity != nil,
                    alreadyAnnounced: &announcedLiveTranscriptRefresh,
                    renderedSource: renderedDoc?.source,
                    onDiskSource: onDiskSource
                ) {
                    TerminalAccessibilityAnnouncer.announce(
                        Self.liveTranscriptRefreshAnnouncement
                    )
                }
                pendingScrollAnchor =
                    landingGeneration == fragmentLandingGeneration ? anchor : nil
                triggerReload(snapshot: onDisk)
                if context == nil { watcherReloadTask = nil }
                return context
            }

            guard !Task.isCancelled, let context, let onDisk, let onDiskSource = onDisk.source else { return }
            // The diff stays off the main actor: difference(from:) on a full
            // rewrite is too expensive for the thread that draws the UI, and
            // it only needs the two captured strings.
            let revision = LineDiffCount.forExternalEdit(
                old: context.old,
                new: onDiskSource,
                isSelfWrite: context.isSelfWrite
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled, generation == watcherReloadGeneration else { return }
                if let revision {
                    onRevision(revision)
                }
                watcherReloadTask = nil
            }
        }
    }

    // MARK: - Error message helpers

    /// Frames a `DocumentLoader` read failure with the file it happened to.
    ///
    /// The interpolated reason is localized where it is produced, in
    /// `DocumentLoader` — framing an English payload in a localized sentence
    /// would be worse than leaving both alone, so the two must stay in step.
    static func readErrorMessage(_ reason: String, pane: DocumentPane) -> String {
        String(
            localized: "Couldn't read \u{201C}\(pane.title)\u{201D}: \(reason)",
            comment:
                "Document pane error; first placeholder is the quoted file name, second is the localized reason"
        )
    }

    /// Static and non-private so a test can assert what the user actually
    /// reads. Note what such a test can and cannot see: `Localizable.xcstrings`
    /// is not a declared SwiftPM resource, so under `swift test` these always
    /// render the source literal. A rendered-string assertion therefore checks
    /// the source only — `DocumentRejectionCopyCatalogTests` reads the catalog
    /// file directly for the other half.
    static func rejectionMessage(
        for reason: DocumentURLValidator.Rejection,
        pane: DocumentPane
    ) -> String {
        // Localized here rather than at the `Text` that renders it: the view
        // uses `Text(String)`, which is the non-localizing initializer, so a
        // raw string built here would reach the user in English regardless of
        // locale. Resolving at construction keeps the call site unchanged.
        let quotedTitle = "\u{201C}\(pane.title)\u{201D}"
        switch reason {
        case .notFileURL:
            return String(
                localized: "Can't open \(quotedTitle): the path is not a local file URL.",
                comment: "Document pane error; the placeholder is the quoted file name")
        case .badExtension:
            let allowed = DocumentURLValidator.allowedExtensions.sorted().joined(separator: ", ")
            return String(
                localized: "Can't open \(quotedTitle): only these file types are supported: \(allowed).",
                comment:
                    "Document pane error; first placeholder is the quoted file name, second is a comma-separated extension list"
            )
        case .tooLarge:
            let cap = DocumentURLValidator.maxFileSizeMegabytes
            return String(
                localized: "Can't open \(quotedTitle): file exceeds the \(cap) MB size limit.",
                comment: "Document pane error; first placeholder is the quoted file name, second is the cap in whole megabytes")
        case .unreadable:
            return String(
                localized: "Can't open \(quotedTitle): the file couldn't be read (missing or no permission).",
                comment: "Document pane error; the placeholder is the quoted file name")
        }
    }
}
