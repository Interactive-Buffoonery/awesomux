import AwesoMuxCore
import DesignSystem
import SwiftUI

/// Typed absolute/`~/` path sheet for opening a remote Markdown snapshot.
/// There is no directory browser — users paste or type a path ending in
/// `.md` / `.markdown`.
struct RemoteMarkdownPathOpenSheet: View {
    let target: RemoteTarget
    let onCancel: () -> Void
    let onOpen: (String) -> Void
    let isOriginCurrent: () -> Bool
    @State private var originChanged = false

    @State private var draftPath: String
    @FocusState private var isPathFocused: Bool

    init(
        target: RemoteTarget,
        initialPath: String = "",
        isOriginCurrent: @escaping () -> Bool = { true },
        onCancel: @escaping () -> Void,
        onOpen: @escaping (String) -> Void
    ) {
        self.target = target
        self.onCancel = onCancel
        self.onOpen = onOpen
        self.isOriginCurrent = isOriginCurrent
        _draftPath = State(initialValue: initialPath)
    }

    var body: some View {
        let normalizedPath = Self.normalizedSupportedPath(draftPath)
        let openDisabledHint = Self.openDisabledAccessibilityHint(forDraft: draftPath)
        let validationMessage = Self.validationMessage(forDraft: draftPath)
        VStack(alignment: .leading, spacing: 16) {
            Text(
                String(
                    localized: "Open Remote Markdown",
                    comment: "Title for the typed-path sheet that opens a remote Markdown file over SSH"
                )
            )
            .awFont(AwFont.Interface.title)
            .accessibilityAddTraits(.isHeader)

            Text(
                String(
                    localized: "Opens a read-only snapshot from \(target.sshDestination).",
                    comment:
                        "Caption under the remote Markdown path sheet title; placeholder is the declared SSH destination"
                )
            )
            .awFont(AwFont.Interface.meta)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Text(
                String(
                    localized: "Remote path",
                    comment: "Label for the remote Markdown absolute or ~/ path field"
                )
            )
            .awFont(AwFont.Interface.label)
            .foregroundStyle(.secondary)

            TextField(Self.pathPlaceholder, text: $draftPath)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled(true)
                .focused($isPathFocused)
                .accessibilityLabel(
                    String(
                        localized: "Remote Markdown path",
                        comment: "Accessibility label for the remote Markdown typed-path field"
                    )
                )
                .accessibilityHint(
                    String(
                        localized:
                            "Enter an absolute path or a path starting with ~/ that ends in .md or .markdown.",
                        comment: "Accessibility hint for the remote Markdown typed-path field"
                    )
                )
                .onSubmit { submit(normalizedPath) }

            if let message = validationMessage {
                Text(message)
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if originChanged {
                Text(RemoteMarkdownReadRouting.originChangedMessage)
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
                Button("Open") {
                    submit(normalizedPath)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(normalizedPath == nil)
                .accessibilityHint(openDisabledHint ?? "", isEnabled: openDisabledHint != nil)
            }
        }
        .padding(20)
        .frame(minWidth: 360, idealWidth: 480)
        // Grouped children, but no container-level label: the title header
        // above already names the dialog, and repeating it here double-speaks
        // the name on presentation.
        .accessibilityElement(children: .contain)
        .onChange(of: validationMessage) { _, newMessage in
            // Announce the error where the user is typing: VoiceOver may never
            // land on the disabled Open button carrying the same hint, and
            // SwiftUI has no live-region modifier, so the transition itself is
            // the announcement. The message is constant while invalid (no
            // per-keystroke spam); clearing the field stays silent.
            if let newMessage {
                TerminalAccessibilityAnnouncer.announce(newMessage)
            }
        }
        .onAppear { isPathFocused = true }
    }

    private static let pathPlaceholder = String(
        localized: "/absolute/path/file.md or ~/path/file.md",
        comment: "Placeholder example for the remote Markdown typed-path field"
    )

    static func normalizedSupportedPath(_ draft: String) -> String? {
        RemoteMarkdownReference.normalizedTypedPath(draft)
    }

    /// The visible validation caption: present only for a non-empty draft that
    /// fails the typed-path gate. Empty drafts show no error — the disabled
    /// Open button's hint covers that case.
    static func validationMessage(forDraft draft: String) -> String? {
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            normalizedSupportedPath(draft) == nil
        else {
            return nil
        }
        return String(
            localized: "Enter an absolute /… or ~/… path ending in .md or .markdown.",
            comment: "Validation caption when the remote Markdown typed path is unsupported"
        )
    }

    /// Why the Open button is disabled, for VoiceOver. Empty field gets an
    /// enablement hint; a non-empty unsupported path reuses the visual caption.
    static func openDisabledAccessibilityHint(forDraft draft: String) -> String? {
        guard normalizedSupportedPath(draft) == nil else { return nil }
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(
                localized: "Enter a remote Markdown path to enable Open",
                comment:
                    "Accessibility hint for the disabled Open button when the remote Markdown path field is empty"
            )
        }
        return validationMessage(forDraft: draft)
    }

    private func submit(_ path: String?) {
        guard let path else { return }
        guard isOriginCurrent() else {
            if !originChanged {
                originChanged = true
                TerminalAccessibilityAnnouncer.announce(RemoteMarkdownReadRouting.originChangedMessage)
            }
            return
        }
        onOpen(path)
    }
}
