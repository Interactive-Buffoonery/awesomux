import AppKit
import DesignSystem
import SwiftUI

// MARK: - Metadata

/// Bundle-derived facts shown in the About window. Version and revision come
/// from whatever the running bundle carries — dev builds use a `.dev` bundle id
/// and a tag-derived version, so nothing here is hardcoded. The `infoValue`
/// closure is injected so the formatting can be unit-tested against missing /
/// empty / malformed values without a real bundle.
struct AboutInfo {
    /// Marketing version with build, e.g. `0.3.0 (128)`; falls back to the
    /// bare version, the bare build, or "Development" for a non-bundle run.
    let version: String
    /// Short git revision the build was stamped from, or `nil` when the bundle
    /// carries no (or an empty) `AwesoMuxSourceRevision` — e.g. `swift run`.
    let sourceRevision: String?

    init(infoValue: (String) -> Any?) {
        version = Self.formatVersion(
            short: infoValue("CFBundleShortVersionString") as? String,
            build: infoValue("CFBundleVersion") as? String
        )
        sourceRevision = Self.normalized(infoValue("AwesoMuxSourceRevision") as? String)
    }

    /// Trim and treat a blank string as absent — every info value goes through
    /// this so a whitespace-only key never renders literally.
    static func normalized(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    static func formatVersion(short: String?, build: String?) -> String {
        let version = normalized(short)
        let build = normalized(build)
        switch (version, build) {
        case let (.some(version), .some(build)): return "\(version) (\(build))"
        case let (.some(version), .none): return version
        case let (.none, .some(build)): return build
        case (.none, .none):
            return String(
                localized: "Development",
                comment: "About window version value shown for a non-release local build")
        }
    }
}

extension AboutInfo {
    init(bundle: Bundle = .main) {
        self.init(infoValue: { bundle.object(forInfoDictionaryKey: $0) })
    }
}

// MARK: - Credits

/// A bundled third-party component and its shipped license file. The file paths
/// mirror `script/build_and_run.sh`'s `required_license_files`; when a license
/// URL fails to resolve the "View license" button is hidden entirely. The
/// credits test asserts each entry exists in the source `Resources/Licenses`
/// tree AND is listed in `required_license_files`, so a manifest that drifts
/// from the shipped/copied set fails CI rather than silently dropping a license.
struct AboutCreditDocument: Identifiable {
    var id: String { [resource, ext].compactMap { $0 }.joined(separator: ".") }
    let label: String
    let resource: String
    let ext: String?
}

struct AboutCredit: Identifiable {
    var id: String { name }
    let name: String
    let attribution: String
    /// Resource name (without extension) under `Licenses/<subdirectory>`.
    let resource: String
    /// File extension, or `nil` for extension-less files like `LICENSE`.
    let ext: String?
    /// Subdirectory beneath the bundle's `Licenses/` folder.
    let subdirectory: String
    /// Optional secondary NOTICE file (Apache-2.0 components).
    let notice: (resource: String, ext: String?)?
    let primaryLabel: String?
    let noticeLabel: String?
    let additionalDocuments: [AboutCreditDocument]

    init(
        name: String,
        attribution: String,
        resource: String,
        ext: String?,
        subdirectory: String,
        notice: (resource: String, ext: String?)? = nil,
        primaryLabel: String? = nil,
        noticeLabel: String? = nil,
        additionalDocuments: [AboutCreditDocument] = []
    ) {
        self.name = name
        self.attribution = attribution
        self.resource = resource
        self.ext = ext
        self.subdirectory = subdirectory
        self.notice = notice
        self.primaryLabel = primaryLabel
        self.noticeLabel = noticeLabel
        self.additionalDocuments = additionalDocuments
    }

    var documents: [AboutCreditDocument] {
        var result = [
            AboutCreditDocument(
                label: primaryLabel
                    ?? String(localized: "License", comment: "Button opening a bundled third-party license file"),
                resource: resource,
                ext: ext)
        ]
        if let notice {
            result.append(
                AboutCreditDocument(
                    label: noticeLabel
                        ?? String(localized: "Notice", comment: "Button opening a bundled third-party notice file"),
                    resource: notice.resource,
                    ext: notice.ext))
        }
        result.append(contentsOf: additionalDocuments)
        return result
    }

    static let all: [AboutCredit] = [
        AboutCredit(
            name: "Sparkle",
            attribution: "Software updates — MIT",
            resource: "LICENSE", ext: nil, subdirectory: "Sparkle"),
        AboutCredit(
            name: "libghostty",
            attribution: "Ghostty terminal core — MIT",
            resource: "LICENSE", ext: nil, subdirectory: "Ghostty"),
        AboutCredit(
            name: "iTerm2 Color Schemes",
            attribution: String(
                localized: "Terminal color schemes — MIT",
                comment: "About credit for iTerm2 Color Schemes and its license"),
            resource: "LICENSE", ext: nil, subdirectory: "iTerm2ColorSchemes"),
        AboutCredit(
            name: "zmx",
            attribution: "Session daemon — MIT",
            resource: "LICENSE", ext: nil, subdirectory: "zmx"),
        AboutCredit(
            name: "swift-markdown",
            attribution: "Markdown rendering — Apache-2.0",
            resource: "LICENSE", ext: "txt", subdirectory: "swift-markdown",
            notice: (resource: "NOTICE", ext: "txt")),
        AboutCredit(
            name: "swift-cmark",
            attribution: "CommonMark parser — BSD-2-Clause",
            resource: "COPYING", ext: nil, subdirectory: "swift-cmark"),
        AboutCredit(
            name: "swift-toml",
            attribution: "TOML config parsing — MIT",
            resource: "LICENSE", ext: "md", subdirectory: "swift-toml"),
        AboutCredit(
            name: "Geist Sans",
            attribution: "Interface font — SIL OFL 1.1",
            resource: "OFL", ext: "txt", subdirectory: "Geist"),
        AboutCredit(
            name: "Hack Nerd Font Mono",
            attribution: "Terminal font — MIT, public domain, and Bitstream Vera",
            resource: "LICENSE", ext: "md", subdirectory: "HackNerdFontMono"),
        AboutCredit(
            name: "OpenMono Nerd",
            attribution: String(
                localized: "Terminal font — SIL OFL 1.1",
                comment: "About credit for OpenMono Nerd and its license"),
            resource: "OFL", ext: "txt", subdirectory: "OpenMonoNerd"),
        AboutCredit(
            name: "Selenized",
            attribution: "Terminal color scheme — MIT",
            resource: "LICENSE", ext: nil, subdirectory: "Selenized"),
        AboutCredit(
            name: "FreeType",
            attribution: "Font rendering — FreeType License or GPL-2.0-or-later",
            resource: "LICENSE", ext: "TXT", subdirectory: "FreeType",
            primaryLabel: String(localized: "Overview", comment: "Button opening a component's license overview"),
            additionalDocuments: [
                AboutCreditDocument(
                    label: String(
                        localized: "FreeType License",
                        comment: "Button opening the FreeType License text"),
                    resource: "FTL", ext: "TXT"),
                AboutCreditDocument(
                    label: String(localized: "GPL v2", comment: "Button opening the GPL version 2 text"),
                    resource: "GPLv2", ext: "TXT"),
            ]),
        AboutCredit(
            name: "libpng",
            attribution: "PNG image support — libpng-2.0",
            resource: "LICENSE", ext: nil, subdirectory: "libpng"),
        AboutCredit(
            name: "zlib",
            attribution: "Compression — Zlib",
            resource: "LICENSE", ext: nil, subdirectory: "zlib"),
        AboutCredit(
            name: "Oniguruma",
            attribution: "Regular expressions — BSD-2-Clause",
            resource: "COPYING", ext: nil, subdirectory: "Oniguruma"),
        AboutCredit(
            name: "GNU gettext libintl",
            attribution: "Localization — LGPL-2.1-or-later",
            resource: "COPYING", ext: "LIB", subdirectory: "GNU-gettext"),
        AboutCredit(
            name: "Dear Bindings",
            attribution: "C bindings for Dear ImGui — MIT",
            resource: "LICENSE", ext: "txt", subdirectory: "DearBindings"),
        AboutCredit(
            name: "Dear ImGui",
            attribution: "Immediate-mode UI — MIT",
            resource: "LICENSE", ext: "txt", subdirectory: "DearImGui"),
        AboutCredit(
            name: "sentry-native",
            attribution: "Crash reporting runtime — MIT",
            resource: "LICENSE", ext: nil, subdirectory: "sentry-native"),
        AboutCredit(
            name: "MPack",
            attribution: "MessagePack serialization — MIT",
            resource: "LICENSE", ext: nil, subdirectory: "MPack"),
        AboutCredit(
            name: "stb_image",
            attribution: String(
                localized: "Image decoding — MIT or public domain",
                comment: "About credit for the stb_image library and its license choices"),
            resource: "LICENSE", ext: nil, subdirectory: "stb-image"),
        AboutCredit(
            name: "stb_image_resize",
            attribution: String(
                localized: "Image resizing — MIT or public domain",
                comment: "About credit for the stb_image_resize library and its license choices"),
            resource: "LICENSE", ext: nil, subdirectory: "stb-image-resize"),
        AboutCredit(
            name: "Google Breakpad",
            attribution: "Crash handling — BSD-3-Clause and bundled notices",
            resource: "LICENSE", ext: nil, subdirectory: "Breakpad"),
        AboutCredit(
            name: "simdutf",
            attribution: "Unicode processing — Apache-2.0 or MIT; BSD-3-Clause notice",
            resource: "LICENSE-MIT", ext: nil, subdirectory: "simdutf",
            notice: (resource: "NOTICE-BSD3", ext: nil),
            primaryLabel: String(localized: "MIT License", comment: "Button opening an MIT license text"),
            noticeLabel: String(localized: "BSD Notice", comment: "Button opening a BSD license notice"),
            additionalDocuments: [
                AboutCreditDocument(
                    label: String(localized: "Apache License", comment: "Button opening an Apache license text"),
                    resource: "LICENSE-APACHE", ext: nil)
            ]),
        AboutCredit(
            name: "uucode",
            attribution: String(
                localized: "Unicode tables and grapheme handling — MIT and Unicode License V3",
                comment: "About credit for uucode and its Unicode data"),
            resource: "LICENSE", ext: "md", subdirectory: "uucode",
            notice: (resource: "LICENSE_unicode", ext: nil),
            additionalDocuments: [
                AboutCreditDocument(
                    label: String(localized: "Decoder Notice", comment: "Button opening the UTF-8 decoder notice"),
                    resource: "LICENSE_Bjoern_Hoehrmann", ext: nil)
            ]),
        AboutCredit(
            name: "Highway",
            attribution: "SIMD operations — Apache-2.0 and BSD-3-Clause",
            resource: "LICENSE", ext: nil, subdirectory: "Highway",
            notice: (resource: "LICENSE-BSD3", ext: nil)),
        AboutCredit(
            name: "glslang",
            attribution: "Shader compilation — bundled open-source licenses",
            resource: "LICENSE", ext: "txt", subdirectory: "glslang"),
        AboutCredit(
            name: "SPIRV-Cross",
            attribution: "Shader translation — Apache-2.0 and Khronos notice",
            resource: "LICENSE", ext: nil, subdirectory: "SPIRV-Cross",
            notice: (resource: "KhronosFreeUse", ext: "txt")),
        AboutCredit(
            name: "Wuffs",
            attribution: "Image decoding — Apache-2.0 or MIT",
            resource: "LICENSE", ext: nil, subdirectory: "Wuffs",
            primaryLabel: String(localized: "Overview", comment: "Button opening a component's license overview"),
            additionalDocuments: [
                AboutCreditDocument(
                    label: String(localized: "Apache License", comment: "Button opening an Apache license text"),
                    resource: "LICENSE-APACHE", ext: nil),
                AboutCreditDocument(
                    label: String(localized: "MIT License", comment: "Button opening an MIT license text"),
                    resource: "LICENSE-MIT", ext: nil),
            ]),
        AboutCredit(
            name: "z2d",
            attribution: String(
                localized: "2D rasterization — MPL-2.0", comment: "About credit for the z2d rasterization library and its license"),
            resource: "COPYING", ext: nil, subdirectory: "z2d",
            notice: (resource: "LICENSE", ext: nil)),
        AboutCredit(
            name: "Zig compiler runtime",
            attribution: "Compiler support runtime — MIT",
            resource: "LICENSE", ext: nil, subdirectory: "Zig"),
    ]

    func url(for document: AboutCreditDocument, in bundle: Bundle = .main) -> URL? {
        return bundle.url(
            forResource: document.resource, withExtension: document.ext,
            subdirectory: "Licenses/\(subdirectory)")
    }
}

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
                .fill(Color.aw.surface.window)
                .awShadow(.sheet, rendering: .composited)
        }
        .clipShape(RoundedRectangle(cornerRadius: AwRadius.window))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.window)
                .stroke(Color.aw.border2, lineWidth: 0.5)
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
                .awFont(AwFont.UI.title)
                .foregroundStyle(Color.aw.text)

            Text(
                String(
                    localized: "A native terminal for agents",
                    comment: "About window tagline shown under the app name")
            )
            .awFont(AwFont.UI.meta)
            .foregroundStyle(Color.aw.text2)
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
                .awFont(AwFont.UI.label)
                .foregroundStyle(Color.aw.text2)
                .lineLimit(1)
            Spacer(minLength: 12)
            Text(value)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.aw.text)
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
                .awFont(AwFont.UI.label)
                .foregroundStyle(Color.aw.text3)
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
                    .fill(Color.aw.surface.elevated)
            )
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.panel)
                    .stroke(Color.aw.border, lineWidth: 0.5)
            }
        }
    }

    private func creditRow(_ credit: AboutCredit) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(credit.name)
                .awFont(AwFont.UI.body)
                .foregroundStyle(Color.aw.text)
            Text(credit.attribution)
                .awFont(AwFont.UI.meta)
                .foregroundStyle(Color.aw.text2)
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
                .awFont(AwFont.UI.meta)
                .foregroundStyle(Color.aw.text3)
        }
        .buttonStyle(.link)
    }
}
