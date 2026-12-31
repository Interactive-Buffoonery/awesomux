import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct AgentPullRequestControls: View {
    let session: TerminalSession
    let pane: TerminalPane
    let store: SessionStore
    var closeMenu: (() -> Void)?
    private var menuOnly: Bool { closeMenu != nil }
    @Environment(\.awAccent) private var accentResolver
    private let links = TerminalPRLinks.shared

    var hasBadge: Bool {
        !links.links(session: session, pane: pane).isEmpty || links.candidate(session: session, pane: pane) != nil
    }

    func menuContent(close: @escaping () -> Void) -> Self {
        Self(session: session, pane: pane, store: store, closeMenu: close)
    }

    var body: some View {
        let linked = links.links(session: session, pane: pane)
        VStack(alignment: .leading, spacing: 4) {
            if menuOnly, linked.count == 1, let url = linked.first {
                menu(url)
            } else if menuOnly, !linked.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(linked, id: \.absoluteString) { url in menu(url) }
                    }
                }
                .frame(height: min(CGFloat(linked.count) * 188, 380))
            } else if let first = linked.first {
                let visible = linked.first { links.isVisible($0, session: session, pane: pane) }
                if linked.count == 1 {
                    let hint = visible != nil ? String(localized: "Hide Pull Request") : String(localized: "Show Pull Request")
                    Button {
                        links.toggle(first, session: session, pane: pane, store: store)
                    } label: {
                        badge(first, visible: visible != nil, additional: 0)
                    }
                    .buttonStyle(.plain)
                    .help(hint)
                    .accessibilityLabel(Text(verbatim: reference(first)))
                    .accessibilityHint(hint)
                    .accessibilityActions { actions(first) }
                } else {
                    let title = String(
                        localized: "Linked Pull Requests", comment: "Title of the menu on the agent card’s pull request badge.")
                    AppDropdown(items: dropdownItems(linked, visible: visible), menuTitle: title) {
                        badge(visible ?? first, visible: visible != nil, additional: linked.count - 1)
                    }
                    .accessibilityLabel(title)
                    .accessibilityValue(Text(verbatim: reference(visible ?? first)))
                    .accessibilityHint("Opens menu")
                    .help(title)
                    .accessibilityActions { actions(visible ?? first) }
                }
            }
            if menuOnly || linked.isEmpty, let candidate = links.candidate(session: session, pane: pane) {
                Button(String(localized: "Link PR #\(candidate.lastPathComponent)")) {
                    links.link(candidate, session: session, pane: pane)
                    closeMenu?()
                }
                .awFont(AwFont.Mono.pill)
                .awButtonStyle(.link)
                .help(candidate.absoluteString)
            }
            if menuOnly {
                Button {
                    closeMenu?()
                    promptToLink()
                } label: {
                    Label(
                        linked.isEmpty
                            ? String(localized: "Link PR…", comment: "Open a dialog to paste the first pull request URL for an agent.")
                            : String(
                                localized: "Link another PR…", comment: "Open a dialog to attach another pull request to the same agent."),
                        systemImage: "plus"
                    )
                }
                .awFont(AwFont.Interface.meta)
                .awButtonStyle(.link)
            }
        }
    }

    private func badge(_ url: URL, visible: Bool, additional: Int) -> some View {
        let accent = Color.awesoMux.accentOnChrome(accentResolver.accent)
        return HStack(spacing: 4) {
            Label("#\(url.lastPathComponent)" + (additional > 0 ? " +\(additional)" : ""), systemImage: "arrow.triangle.pull")
            if additional > 0 {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .medium))
                    .accessibilityHidden(true)
            }
        }
        .awFont(AwFont.Mono.pill)
        .foregroundStyle(visible ? Color.awesoMux.surface.chrome : accent)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(visible ? accent : accent.opacity(0.12), in: Capsule())
        .fixedSize()
    }

    private func reference(_ url: URL) -> String {
        "\(url.pathComponents[2]) #\(url.lastPathComponent)"
    }

    private func dropdownItems(_ linked: [URL], visible: URL?) -> [AppDropdownItem] {
        let groups = Dictionary(grouping: linked, by: reference)
        var items = linked.map { url in
            let name = reference(url)
            let title = groups[name]?.count == 1 ? name : url.absoluteString
            return AppDropdownItem(
                title: title, id: url, isSelected: url == visible,
                accessibilityHint: url == visible ? String(localized: "Hide Pull Request") : String(localized: "Show Pull Request")
            ) {
                links.toggle(url, session: session, pane: pane, store: store)
            }
        }
        items.append(.separator)
        if let candidate = links.candidate(session: session, pane: pane) {
            items.append(
                AppDropdownItem(
                    title: String(
                        localized: "Link PR \(reference(candidate))",
                        comment: "Menu action to attach a detected repository and pull request number."), id: candidate
                ) {
                    links.link(candidate, session: session, pane: pane)
                })
        }
        items.append(
            AppDropdownItem(
                title: String(localized: "Link another PR…", comment: "Open a dialog to attach another pull request to the same agent."),
                action: promptToLink))
        return items
    }

    private func promptToLink() {
        Task { await links.promptToLink(session: session, pane: pane, store: store) }
    }

    private func menu(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "\(url.pathComponents.dropFirst().prefix(2).joined(separator: "/")) #\(url.lastPathComponent)")
                .help(url.absoluteString)
                .awFont(AwFont.Mono.meta).foregroundStyle(Color.awesoMux.text3)
            actions(url)
                .awFont(AwFont.Interface.label)
                .buttonStyle(AppMenuRowButtonStyle(tone: Color.awesoMux.text3, filled: false))
        }
    }

    @ViewBuilder private func actions(_ url: URL) -> some View {
        Button {
            closeMenu?()
            links.toggle(url, session: session, pane: pane, store: store)
        } label: {
            Label(
                links.isVisible(url, session: session, pane: pane)
                    ? String(localized: "Hide Pull Request") : String(localized: "Show Pull Request"), systemImage: "sidebar.right"
            )
            .padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 30, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(AppMenuRowButtonStyle(tone: Color.awesoMux.accentOnChrome(accentResolver.accent), filled: true))
        Button {
            closeMenu?()
            GhosttyRuntime.openURL(url)
        } label: {
            Label("Open in Browser", systemImage: "safari").padding(.horizontal, 8).frame(
                maxWidth: .infinity, minHeight: 30, alignment: .leading
            ).contentShape(Rectangle())
        }
        Button {
            closeMenu?()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        } label: {
            Label("Copy URL", systemImage: "doc.on.doc").padding(.horizontal, 8).frame(
                maxWidth: .infinity, minHeight: 30, alignment: .leading
            ).contentShape(Rectangle())
        }
        Button {
            closeMenu?()
            links.unlink(url, session: session, pane: pane)
        } label: {
            Label("Unlink Pull Request", systemImage: "minus.circle").padding(.horizontal, 8).frame(
                maxWidth: .infinity, minHeight: 30, alignment: .leading
            ).contentShape(Rectangle())
        }
    }
}

struct AgentCardMenu: View {
    @Binding var isPresented: Bool
    let controls: AgentPullRequestControls?
    let dismissReminder: (() -> Void)?
    @Environment(\.awAccent) private var accentResolver
    @State private var height: CGFloat = 168

    var body: some View {
        AppDropdownPresenter(
            isPresented: $isPresented, title: String(localized: "Agent actions"),
            contentSize: CGSize(width: 260, height: height), anchorGap: AwSpacing.overlayGap
        ) { close in
            VStack(alignment: .leading, spacing: 4) {
                controls?.menuContent(close: close)
                if let dismissReminder {
                    Button {
                        close()
                        dismissReminder()
                    } label: {
                        Text(String(localized: "Dismiss attention reminder"))
                            .awFont(AwFont.Interface.label)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(AppMenuRowButtonStyle(tone: Color.awesoMux.text3, filled: false))
                    .help(String(localized: "Dismisses the reminder without approving or denying a permission request"))
                }
            }
            .padding(6)
            .frame(width: 260, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.height.rounded(.up)
            } action: {
                height = $0
            }
            .modifier(AppMenuChrome(accent: Color.awesoMux.accentOnChrome(accentResolver.accent)))
        }
        .onDisappear { isPresented = false }
    }
}

struct AgentCardSecondaryClick: NSViewRepresentable {
    var action: () -> Void
    func makeNSView(context: Context) -> ClickView {
        let view = ClickView()
        view.action = action
        return view
    }
    func updateNSView(_ view: ClickView, context: Context) { view.action = action }
    final class ClickView: NSView {
        var action: () -> Void = {}
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard bounds.contains(convert(point, from: superview)),
                let event = NSApp.currentEvent,
                event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            else { return nil }
            return self
        }
        override func rightMouseDown(with event: NSEvent) { action() }
        override func mouseDown(with event: NSEvent) { action() }
    }
}
