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
