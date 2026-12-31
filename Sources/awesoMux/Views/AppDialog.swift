import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI

@MainActor
enum AppDialog {
    static weak var settings: AppSettingsStore?

    static var primary: NSWindow? {
        NSApp?.awesoMuxPrimaryContentWindow
    }

    /// Keep pending requests tied to their workspace while the window is hidden.
    static var sheetOwner: NSWindow? {
        primary
            ?? NSApp?.windows.first {
                $0.isAwesoMuxPrimaryContentWindow && ($0.isMiniaturized || NSApp.isHidden)
            }
    }

    static func confirmation(_ configuration: AwModalConfiguration) -> AwModal {
        confirmation(configuration) { EmptyView() }
    }

    static func confirmation<Content: View>(
        _ configuration: AwModalConfiguration,
        @ViewBuilder content: () -> Content
    ) -> AwModal {
        let modalContent = content()
        return AwModal(title: configuration.title) { finish in
            AwModalView(
                configuration: configuration, content: { modalContent },
                onDecision: { decision in
                    finish(decision == .confirm ? .OK : .cancel)
                }
            )
            .dialogAppearance()
        }
    }

    static func confirm(_ configuration: AwModalConfiguration, on window: NSWindow?) async -> NSApplication.ModalResponse {
        let parent = window ?? primary
        while let parent, !parent.isVisible || parent.attachedSheet != nil {
            guard await waitForSheetSlot(on: parent) else { return .abort }
        }
        return await confirmation(configuration).run(on: parent)
    }

    /// A clipboard or transfer request can arrive while another decision owns
    /// the window. Keep the original owner, and stop waiting if it closes.
    static func waitForSheetSlot(on parent: NSWindow?) async -> Bool {
        guard let parent, !parent.isVisible || parent.attachedSheet != nil else { return !Task.isCancelled }
        let center = NotificationCenter.default
        let (events, continuation) = AsyncStream<Void>.makeStream()
        let changes = [
            NSWindow.didEndSheetNotification, NSWindow.didDeminiaturizeNotification,
            NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
        ]
        var observers = changes.map { name in
            center.addObserver(forName: name, object: parent, queue: .main) { _ in
                continuation.yield(())
            }
        }
        observers.append(
            center.addObserver(forName: NSApplication.didUnhideNotification, object: NSApp, queue: .main) { _ in
                continuation.yield(())
            })
        observers.append(
            center.addObserver(forName: NSWindow.willCloseNotification, object: parent, queue: .main) { _ in
                continuation.finish()
            })
        defer {
            for observer in observers { center.removeObserver(observer) }
            continuation.finish()
        }

        var iterator = events.makeAsyncIterator()
        while !parent.isVisible || parent.attachedSheet != nil {
            guard parent.isVisible || parent.isMiniaturized || NSApp.isHidden,
                await iterator.next() != nil
            else { return false }
        }
        return !Task.isCancelled
    }

    static func choose(
        title: String, detail: String, rows: [DialogChoice], selected: Int? = nil,
        action: String
    ) async -> Int? {
        guard let parent = sheetOwner, await waitForSheetSlot(on: parent) else { return nil }
        var result: Int?
        let panel = AwModal(title: title) { finish in
            DialogPicker(
                title: title, detail: detail, rows: rows, action: action,
                selection: selected
            ) { index in
                result = index
                finish(index == nil ? .cancel : .OK)
            }
            .dialogAppearance()
        }
        guard await panel.run(on: parent) == .OK else { return nil }
        return result
    }

    /// Keep recovery details selectable until dismissed or superseded in this window.
    static func notice(
        _ title: String, _ detail: String = "", in owner: NSWindow? = nil,
        actionTitle: String? = nil, action: (() -> Void)? = nil
    ) {
        guard let content = (owner ?? primary ?? NSApp.keyWindow)?.contentView else {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = detail
            alert.runModal()
            return
        }
        let identifier = NSUserInterfaceItemIdentifier("awesoMux.dialogNotice")
        func dismissNotice(in content: NSView, returningTo previous: NSView? = nil) {
            guard let host = content.subviews.first(where: { $0.identifier == identifier }) else { return }
            let window = content.window
            let hasKeyboardFocus = (window?.firstResponder as? NSView)?.isDescendant(of: host) == true
            let hasVoiceOverFocus = SidebarInteractionMonitor.containsAccessibilityElement(
                NSApp.accessibilityFocusedUIElement, in: host)
            host.removeFromSuperview()
            guard let window, window.isKeyWindow, hasKeyboardFocus || hasVoiceOverFocus else { return }
            if hasKeyboardFocus {
                window.makeFirstResponder(previous?.window === window ? previous : window.initialFirstResponder)
            }
            let target = window.firstResponder as? NSView ?? content
            NSAccessibility.post(element: target, notification: .focusedUIElementChanged)
        }
        dismissNotice(in: content)
        let previous = content.window?.firstResponder as? NSView
        let width = min(380, max(1, content.bounds.width - 24))
        let host = NSHostingView(
            rootView: DialogNotice(title: title, detail: detail, actionTitle: actionTitle, action: action) {
                [weak content, weak previous] in
                if let content { dismissNotice(in: content, returningTo: previous) }
            }
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            .dialogAppearance())
        host.identifier = identifier
        // A SwiftUI window manages layout inside its hosting view. Position the
        // notice in the content view's coordinates and follow its top-right edge.
        let size = host.fittingSize
        let safe = content.safeAreaRect
        let originY = content.isFlipped ? safe.minY + 12 : safe.maxY - size.height - 12
        host.frame = NSRect(origin: NSPoint(x: safe.maxX - size.width - 12, y: originY), size: size)
        host.autoresizingMask = [.minXMargin, content.isFlipped ? .maxYMargin : .minYMargin]
        content.addSubview(host)
        AccessibilityNotification.Announcement([title, detail].filter { !$0.isEmpty }.joined(separator: ". ")).post()
    }
}

extension View {
    @MainActor @ViewBuilder
    func dialogAppearance() -> some View {
        if let settings = AppDialog.settings {
            appearanceBridge(settings)
        } else {
            self
        }
    }

    func dialogSurface(width: CGFloat = 460) -> some View {
        padding(20)
            .frame(width: width, alignment: .leading)
            .background(Color.awesoMux.surface.chrome)
            .foregroundStyle(Color.awesoMux.text)
            .tint(Color.awesoMux.accent)
            .awFont(AwFont.Interface.body)
            .accessibilityElement(children: .contain)
    }

    func dialogCard(width: CGFloat = 460) -> some View {
        dialogSurface(width: width)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.awesoMux.border2, lineWidth: 1))
            .awShadow(.handle)
            .padding(EdgeInsets(top: 8, leading: 12, bottom: 16, trailing: 12))
    }

    func dialogField() -> some View {
        textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .awFont(AwFont.Interface.body)
            .tint(Color.awesoMux.accent)
    }

    func dialogPickerList(rowCount: Int, rowHeight: CGFloat = 64, maxHeight: CGFloat = 300) -> some View {
        listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background(Color.awesoMux.surface.elevated, in: RoundedRectangle(cornerRadius: AwRadius.panel))
            .frame(height: min(maxHeight, CGFloat(rowCount) * rowHeight + 12))
    }

    func dialogTitle() -> some View {
        awFont(AwFont.Interface.title).foregroundStyle(Color.awesoMux.text)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

struct DialogChoice {
    let name: String
    var detail: String = ""
}

private struct DialogPicker: View {
    let title: String
    let detail: String
    let rows: [DialogChoice]
    let action: String
    @State var selection: Int?
    let resolve: (Int?) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).dialogTitle()
            Text(detail).foregroundStyle(Color.awesoMux.railText).fixedSize(horizontal: false, vertical: true)
            if !rows.isEmpty {
                List(rows.indices, id: \.self, selection: $selection) { index in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(rows[index].name).awFont(AwFont.Interface.label)
                        if !rows[index].detail.isEmpty {
                            Text(rows[index].detail).awFont(AwFont.Interface.meta)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 5)
                    .tag(index)
                }
                .dialogPickerList(rowCount: rows.count)
                .accessibilityLabel(title)
                .focused($focused)
                .onAppear { focused = true }
            }
            HStack {
                Spacer()
                if rows.isEmpty {
                    Button("Cancel") { resolve(nil) }.keyboardShortcut(.defaultAction).awButtonStyle(.primary)
                    Button(action) { resolve(0) }.awButtonStyle(.ghost)
                } else {
                    Button("Cancel") { resolve(nil) }.keyboardShortcut(.cancelAction).awButtonStyle(.ghost)
                    Button(action) { resolve(selection) }.keyboardShortcut(.defaultAction).awButtonStyle(.primary)
                        .disabled(selection == nil)
                }
            }
        }
        .dialogCard(width: 500)
    }
}

private struct DialogNotice: View {
    let title: String
    let detail: String
    let actionTitle: String?
    let action: (() -> Void)?
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Text(title).dialogTitle()
                Spacer()
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("Dismiss")
            }
            if !detail.isEmpty {
                ViewThatFits(in: .vertical) {
                    message
                    ScrollView { message }
                }
                .frame(maxHeight: 180)
                .fixedSize(horizontal: false, vertical: true)
            }
            if let actionTitle, let action {
                Button(actionTitle) {
                    dismiss()
                    action()
                }.awButtonStyle(.primary)
            }
        }
        .padding(16)
        .frame(idealWidth: 380, maxWidth: 420, alignment: .leading)
        .foregroundStyle(Color.awesoMux.text)
        .background(Color.awesoMux.surface.elevated, in: RoundedRectangle(cornerRadius: AwRadius.panel))
        .overlay(RoundedRectangle(cornerRadius: AwRadius.panel).stroke(Color.awesoMux.border2))
        .awShadow(.handle)
    }

    private var message: some View {
        Text(detail).awFont(AwFont.Interface.body).foregroundStyle(Color.awesoMux.kbdText)
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
}

struct DecisionSheet: View {
    let title: String
    let detail: String
    let action: String
    var destructive = true
    var cancelTitle = String(localized: "Cancel")
    let cancel: () -> Void
    let accept: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).dialogTitle()
            ViewThatFits(in: .vertical) {
                description
                ScrollView { description }
            }
            .frame(maxHeight: 280)
            .fixedSize(horizontal: false, vertical: true)
            AwDecisionFooter(
                action: action,
                hint: String(localized: "Press ⌘Return to confirm. Return or Esc cancels."),
                destructive: destructive, cancelTitle: cancelTitle, cancel: cancel, accept: accept)
        }
        .dialogSurface()
    }

    private var description: some View {
        Text(detail).foregroundStyle(Color.awesoMux.railText).fixedSize(horizontal: false, vertical: true)
    }
}
