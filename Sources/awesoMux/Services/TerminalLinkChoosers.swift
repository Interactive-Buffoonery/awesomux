import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct TerminalLocalLinkChooser: View {
    let url: URL
    let complete: (TerminalConfig.LocalLinkDestination, Bool) -> Void
    @State private var remember = false
    @FocusState private var cancelFocused: Bool
    @AccessibilityFocusState private var cancelAccessibilityFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "Open Local Link", comment: "Title of the local terminal link destination sheet.")).dialogTitle()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: AwSpacing.overlayGap) { address }
                VStack(alignment: .trailing, spacing: AwSpacing.overlayGap) { address }
            }
            VStack(spacing: AwSpacing.overlayGap) {
                destinationButton(
                    .terminalBrowser, title: String(localized: "Terminal Browser"), icon: "globe",
                    detail: String(localized: "Open in this workspace", comment: "Local link destination description"))
                destinationButton(
                    .defaultBrowser, title: String(localized: "Default Browser"), icon: "arrow.up.right.square",
                    detail: String(localized: "Open outside awesoMux", comment: "Local link destination description"))
            }
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: AwSpacing.overlayGap) { footer }
                VStack(alignment: .trailing, spacing: AwSpacing.overlayGap) { footer }
            }
        }
        .dialogSurface(width: 490)
        .onExitCommand { complete(.ask, false) }
        .onAppear {
            cancelFocused = true
            cancelAccessibilityFocused = true
        }
    }

    @ViewBuilder private var address: some View {
        Text(verbatim: url.absoluteString)
            .awFont(AwFont.Mono.pill)
            .lineLimit(4)
            .truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        Button(String(localized: "Copy Link", comment: "Copy the full local link.")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
            complete(.ask, false)
        }.awButtonStyle(.ghost)
    }

    @ViewBuilder private var footer: some View {
        Toggle(
            String(localized: "Remember my choice for local links", comment: "Save the selected local link destination."),
            isOn: $remember
        )
        .awFont(AwFont.Interface.label)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        Button(String(localized: "Cancel", comment: "Dismiss the local link chooser.")) { complete(.ask, false) }
            .keyboardShortcut(.defaultAction)
            .awButtonStyle(.primary)
            .focused($cancelFocused)
            .accessibilityFocused($cancelAccessibilityFocused)
    }

    private func destinationButton(_ destination: TerminalConfig.LocalLinkDestination, title: String, icon: String, detail: String)
        -> some View
    {
        Button {
            complete(destination, remember)
        } label: {
            HStack {
                Image(systemName: icon).awFont(AwFont.Interface.title).accessibilityHidden(true)
                VStack(alignment: .leading) {
                    Text(title).awFont(AwFont.Interface.label).foregroundStyle(Color.awesoMux.text)
                    Text(detail).awFont(AwFont.Interface.meta)
                }
                Spacer()
                Image(systemName: "chevron.right").accessibilityHidden(true)
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, AwSpacing.overlayGap)
        }
        .awButtonStyle(.ghost, wraps: true)
    }
}

struct TerminalPRChooser: View {
    let host: String
    let repository: String
    let number: Int
    let needsSetup: Bool
    let linkOnly: () -> Void
    let complete: (TerminalPRDestination, Bool) -> Void
    @State private var remember = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(host).awFont(AwFont.Mono.pill).foregroundStyle(Color.awesoMux.text3)
            Text(verbatim: "\(repository) #\(number)").awFont(AwFont.Interface.title)
            if needsSetup {
                Text(
                    String(
                        localized: "Link this pull request without signing in, or set up a connection to open it in awesoMux.",
                        comment: "Choices for a pull request on an unverified host.")
                )
                .awFont(AwFont.Interface.label).foregroundStyle(Color.awesoMux.text2)
            }
            Toggle(
                String(
                    localized: "Remember for issues and pull requests on \(host)",
                    comment: "Remember where to open GitHub links on a particular host"), isOn: $remember
            )
            .awFont(AwFont.Interface.label)
            ViewThatFits(in: .horizontal) {
                HStack { buttons }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .trailing, spacing: 8) { buttons }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }.dialogSurface(width: 490)
    }

    @ViewBuilder private var buttons: some View {
        Button(String(localized: "Cancel")) { complete(.ask, false) }.keyboardShortcut(.cancelAction).awButtonStyle(.ghost)
        Button(String(localized: "Open in Browser")) { complete(.browser, remember) }.awButtonStyle(.ghost)
        if needsSetup {
            Button(String(localized: "Link PR", comment: "Attach a pull request to the agent card without opening it."), action: linkOnly)
                .awButtonStyle(.ghost)
        }
        Button(needsSetup ? String(localized: "Set Up Connection…") : String(localized: "Open in awesoMux")) {
            complete(.app, remember)
        }.keyboardShortcut(.defaultAction).awButtonStyle(.primary)
    }
}
