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
            } else {
                ForEach(linked, id: \.absoluteString) { url in
                    linkedButton(url)
                }
            }
            if let candidate = links.candidate(session: session, pane: pane) {
                Button {
                    links.link(candidate, session: session, pane: pane)
                    closeMenu?()
                } label: {
                    HStack(spacing: 4) {
                        Text(String(localized: "Link PR"))
                        reference(candidate)
                    }
                }
                .awFont(AwFont.Mono.pill)
                .awButtonStyle(.link)
                .accessibilityLabel(String(localized: "Link PR \(candidate.pathComponents[2]) #\(candidate.lastPathComponent)"))
                .help(candidate.absoluteString)
            }
            if menuOnly || !linked.isEmpty {
                Button {
                    closeMenu?()
                    Task { await links.promptToLink(session: session, pane: pane, store: store) }
                } label: {
                    Label(
                        linked.isEmpty ? String(localized: "Link PR…") : String(localized: "Link another PR…"),
                        systemImage: "plus"
                    )
                }
                .awFont(AwFont.UI.meta)
                .awButtonStyle(.link)
            }
        }
    }

    private func reference(_ url: URL) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: url.pathComponents[2]).lineLimit(1).truncationMode(.middle)
            Text(verbatim: "#\(url.lastPathComponent)").lineLimit(1).layoutPriority(1)
        }
    }

    private func linkedButton(_ url: URL) -> some View {
        let visible = links.isVisible(url, session: session, pane: pane)
        let accent = Color.aw.accentOnChrome(accentResolver.accent)
        return Button {
            links.toggle(url, session: session, pane: pane, store: store)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.pull").accessibilityHidden(true)
                reference(url)
            }
            .awFont(AwFont.Mono.pill)
            .foregroundStyle(visible ? Color.aw.surface.chrome : accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(visible ? accent : accent.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .help(url.absoluteString)
        .accessibilityLabel(Text(verbatim: "\(url.pathComponents[2]) #\(url.lastPathComponent)"))
        .accessibilityHint(visible ? String(localized: "Hide Pull Request") : String(localized: "Show Pull Request"))
        .accessibilityActions { actions(url) }
    }

    private func menu(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "\(url.pathComponents.dropFirst().prefix(2).joined(separator: "/")) #\(url.lastPathComponent)")
                .help(url.absoluteString)
                .awFont(AwFont.Mono.meta).foregroundStyle(Color.aw.text3)
            actions(url)
                .awFont(AwFont.UI.label)
                .buttonStyle(AppMenuRowButtonStyle(tone: Color.aw.text3, filled: false))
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
        .buttonStyle(AppMenuRowButtonStyle(tone: Color.aw.accentOnChrome(accentResolver.accent), filled: true))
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
                            .awFont(AwFont.UI.label)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(AppMenuRowButtonStyle(tone: Color.aw.text3, filled: false))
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
            .modifier(AppMenuChrome(accent: Color.aw.accentOnChrome(accentResolver.accent)))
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
