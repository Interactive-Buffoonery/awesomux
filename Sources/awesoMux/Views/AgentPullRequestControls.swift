import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct AgentPullRequestControls: View {
    let session: TerminalSession
    let pane: TerminalPane
    let store: SessionStore
    var menuOnly = false
    @Environment(\.awAccent) private var accentResolver
    @Environment(\.dismiss) private var dismiss
    private let links = TerminalPRLinks.shared

    var menuContent: Self {
        Self(session: session, pane: pane, store: store, menuOnly: true)
    }

    var body: some View {
        let linked = links.links(session: session, pane: pane)
        VStack(alignment: .trailing, spacing: 4) {
            if menuOnly, linked.count == 1, let url = linked.first {
                menu(url).frame(width: 260)
            } else if menuOnly {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(linked, id: \.absoluteString) { url in menu(url) }
                    }
                }
                .frame(width: 260, height: min(CGFloat(linked.count) * 188, 380))
            } else if let url = linked.first(where: { links.isVisible($0, session: session, pane: pane) }) ?? linked.first {
                let visible = links.isVisible(url, session: session, pane: pane)
                Button {
                    links.toggle(url, session: session, pane: pane, store: store)
                } label: {
                    Label(
                        "#\(url.lastPathComponent)" + (linked.count > 1 ? " +\(linked.count - 1)" : ""), systemImage: "arrow.triangle.pull"
                    )
                    .awFont(AwFont.Mono.pill)
                    .foregroundStyle(visible ? Color.aw.surface.chrome : Color.aw.accentOnChrome(accentResolver.accent))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        visible
                            ? Color.aw.accentOnChrome(accentResolver.accent) : Color.aw.accentOnChrome(accentResolver.accent).opacity(0.12),
                        in: Capsule())
                }
                .buttonStyle(.plain)
                .help(visible ? String(localized: "Hide Pull Request") : String(localized: "Show Pull Request"))
                .accessibilityActions { actions(url) }
            }
            if menuOnly || linked.isEmpty, let candidate = links.candidate(session: session, pane: pane) {
                Button(String(localized: "Link PR #\(candidate.lastPathComponent)")) {
                    links.link(candidate, session: session, pane: pane)
                    if menuOnly { dismiss() }
                }
                .awFont(AwFont.Mono.pill)
                .awButtonStyle(.link)
                .help(candidate.absoluteString)
            }
        }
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
        .padding(6)
    }

    @ViewBuilder private func actions(_ url: URL) -> some View {
        Button {
            if menuOnly { dismiss() }
            links.toggle(url, session: session, pane: pane, store: store)
        } label: {
            Label(
                links.isVisible(url, session: session, pane: pane)
                    ? String(localized: "Hide Pull Request") : String(localized: "Show Pull Request"), systemImage: "sidebar.right"
            )
            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
        .buttonStyle(AppMenuRowButtonStyle(tone: Color.aw.accentOnChrome(accentResolver.accent), filled: true))
        Button {
            if menuOnly { dismiss() }
            GhosttyRuntime.openURL(url)
        } label: {
            Label("Open in Browser", systemImage: "safari").frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
        Button {
            if menuOnly { dismiss() }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        } label: {
            Label("Copy URL", systemImage: "doc.on.doc").frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
        Button {
            if menuOnly { dismiss() }
            links.unlink(url, session: session, pane: pane)
        } label: {
            Label("Unlink Pull Request", systemImage: "link.badge.minus").frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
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
