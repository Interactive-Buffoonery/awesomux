import AppKit
import DesignSystem
import SwiftUI

// MARK: - View

struct AboutWindowView: View {
    private static let repositoryURL = URL(string: "https://github.com/Interactive-Buffoonery/awesomux")!
    private static let licenseURL = URL(
        string: "https://github.com/Interactive-Buffoonery/awesomux/blob/main/LICENSE")!

    private let info = AboutInfo()

    var body: some View {
        VStack(spacing: AwSpacing.sectionGap) {
            identity
            metadata
            credits
            links
        }
        .padding(AwSpacing.panelPadding)
        // Traffic-light clearance is VERTICAL here, not leading: the content is
        // centered in a fixed 360pt column, so nothing ever reaches the lights
        // horizontally — the app icon just started at the band's lower edge.
        // `AwSpacing.titlebar` is the repo's existing "row that abuts the
        // traffic lights" height, so total top inset lands exactly on it.
        .padding(.top, AwSpacing.titlebar - AwSpacing.panelPadding)
        .frame(width: 360)
        // Floating-panel container chrome, mirroring SessionManagerPanel: the
        // hosting NSPanel is clear/non-opaque, so the view draws its own
        // rounded surface, border, and shadow. Closing is the panel's native
        // traffic light.
        .background {
            RoundedRectangle(cornerRadius: AwRadius.window)
                .fill(Color.awesoMux.surface.window)
                .awShadow(.sheet, rendering: .composited)
        }
        .clipShape(RoundedRectangle(cornerRadius: AwRadius.window))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.window)
                .stroke(Color.awesoMux.border2, lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            String(
                localized: "About awesoMux",
                comment: "Accessibility label for the About panel"))
    }

    private var identity: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)

            Text(verbatim: "awesoMux")
                .awFont(AwFont.Interface.title)
                .foregroundStyle(Color.awesoMux.text)

            Text(
                String(
                    localized: "A native terminal for agents",
                    comment: "About window tagline shown under the app name")
            )
            .awFont(AwFont.Interface.meta)
            .foregroundStyle(Color.awesoMux.text2)
        }
    }

    private var metadata: some View {
        VStack(spacing: 6) {
            metadataRow(
                label: String(localized: "Version", comment: "About window field label for the app version"),
                value: info.version)
            if let revision = info.sourceRevision {
                metadataRow(
                    label: String(localized: "Build", comment: "About window field label for the source revision hash"),
                    value: revision)
            }
            metadataRow(
                label: String(localized: "Terminal backend", comment: "About window field label for the terminal engine"),
                value: "libghostty")
        }
    }

    private func metadataRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text2)
                .lineLimit(1)
            Spacer(minLength: 12)
            Text(value)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.text)
                .textSelection(.enabled)
                // The value is the load-bearing part; let it win space over the
                // label so a long localized label can't truncate the version.
                .layoutPriority(1)
        }
        // One VoiceOver stop per row: "Version, 0.3.0 (128)" not two fragments.
        .accessibilityElement(children: .combine)
    }

    private var credits: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Open source", comment: "About window section heading for bundled third-party licenses"))
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text3)
                .accessibilityHeading(.h2)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(AboutCredit.all) { credit in
                        creditRow(credit)
                    }
                }
                .padding(.trailing, 4)
                // Fill the proposed width — unlike the metadata rows (whose
                // Spacers expand them), nothing here is naturally full-width,
                // so without this the card hugs its content and renders
                // narrower than the info rows above it.
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 168)
            .frame(maxWidth: .infinity)
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: AwRadius.panel)
                    .fill(Color.awesoMux.surface.elevated)
            )
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.panel)
                    .stroke(Color.awesoMux.border, lineWidth: 0.5)
            }
        }
    }

    private func creditRow(_ credit: AboutCredit) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(credit.name)
                .awFont(AwFont.Interface.body)
                .foregroundStyle(Color.awesoMux.text)
            Text(credit.attribution)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text2)
                .fixedSize(horizontal: false, vertical: true)
            // Stack document links so multi-license components remain inside
            // the fixed window width under longer localizations. The accessible
            // labels retain each visible document label verbatim for Voice
            // Control's Label in Name requirement (WCAG 2.5.3).
            VStack(alignment: .leading, spacing: 2) {
                ForEach(credit.documents) { document in
                    if let url = credit.url(for: document) {
                        Button(document.label) {
                            openReadable(url)
                        }
                        .buttonStyle(.link)
                        .accessibilityLabel(
                            String(
                                localized: "View \(document.label) for \(credit.name)",
                                comment:
                                    "Accessibility label for a button opening one of a component's bundled license or notice documents. Arguments are the document label and component name."
                            ))
                    }
                }
            }
        }
    }

    /// Bundled license files are extension-less (`LICENSE`, `COPYING`) or `.md`,
    /// which often have no default handler — `NSWorkspace.open` then silently
    /// returns false. Fall back to revealing the file in Finder so the button
    /// always does something observable.
    private func openReadable(_ url: URL) {
        guard !NSWorkspace.shared.open(url) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private var links: some View {
        HStack(spacing: 18) {
            Link(String(localized: "GitHub", comment: "About window link to the project repository"), destination: Self.repositoryURL)
            Link(String(localized: "License", comment: "About window link to the project's own MIT license"), destination: Self.licenseURL)
            Spacer()
            Text(verbatim: "MIT")
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text3)
        }
        .buttonStyle(.link)
    }
}
