import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI

/// Supply appearance values to each SwiftUI root. Views that must redraw
/// on accent changes read `\.awAccent` from the environment. The bare
/// `Color.awesoMux.accent` getter reads `AwAccentRuntime.current` without
/// registering a SwiftUI dependency.
///
/// The primary scene in `AwesoMuxApp` updates that shared value. Writing
/// here would give every window its own writer for the same accent.
struct AppearanceBridge: ViewModifier {
    let appSettingsStore: AppSettingsStore

    /// Held so a later theme change can reach the window, not just the first
    /// attach — `WindowAccessor` fires only on `viewDidMoveToWindow`.
    @State private var hostWindow: NSWindow?

    func body(content: Content) -> some View {
        // Observe only appearance so unrelated settings edits skip this tree.
        let appearance = appSettingsStore.appearance.value
        let accent = AwAccent(configAccent: appearance.accent)

        content
            .environment(\.awAccent, AwAccentResolver(accent: accent))
            .environment(\.awGlowStrength, appearance.glowStrength)
            .environment(\.awAnimateAgentSpinners, appearance.animateAgentSpinners)
            // Resolve the configured UI font family into the environment so the
            // `awFont` modifier renders it, falling back safely when it's
            // "system", not installed, or not proportional (INT-367).
            .environment(\.awUIFont, AwUIFontResolver.resolvedForSystem(rawFamily: appearance.uiFont))
            // Drive chrome text scaling (INT-237): the continuous user factor
            // that every `awFont` call site multiplies into its scaled size.
            .awTextScale(appearance.uiTextScale)
            // Detached hosting views inherit the system theme even when the
            // main window overrides it. Apply the user's theme to each root.
            .preferredColorScheme(appearance.theme.colorScheme)
            // Switching back to System with `.preferredColorScheme(nil)`
            // can leave an NSWindow override behind. Clear it explicitly.
            .background(WindowAccessor { hostWindow = $0 })
            .onChange(of: appearance.theme) { _, _ in
                syncWindowAppearance(appearance.theme.colorScheme)
            }
            .onAppear { syncWindowAppearance(appearance.theme.colorScheme) }
    }
}

extension AppearanceBridge {
    @MainActor
    fileprivate func syncWindowAppearance(_ scheme: ColorScheme?) {
        guard let hostWindow else { return }
        switch scheme {
        case .none: hostWindow.appearance = nil
        case .dark: hostWindow.appearance = NSAppearance(named: .darkAqua)
        case .light: hostWindow.appearance = NSAppearance(named: .aqua)
        @unknown default: hostWindow.appearance = nil
        }
    }
}

extension AwUIFontResolver {
    /// Build a resolver from a raw `appearance.ui_font` value using the cached
    /// installed-proportional-family index. `DesignSystem` owns the fallback
    /// policy (`init(rawFamily:canonicalFamily:)`); this supplies the AppKit probe.
    ///
    /// The match is case-insensitive and returns the catalog's own spelling:
    /// `Font.custom`/`NSFontManager` resolve family names case-insensitively, so
    /// a hand-edited `ui_font = "helvetica neue"` must render Helvetica Neue —
    /// and the picker must label it as installed — not silently fall back.
    @MainActor
    static func resolvedForSystem(rawFamily: String) -> AwUIFontResolver {
        AwUIFontResolver(rawFamily: rawFamily) {
            SettingsFontFamily.proportionalFamilyIndex()[$0.lowercased()]
        }
    }
}

extension View {
    /// Install near the root of each window's view tree.
    func appearanceBridge(_ appSettingsStore: AppSettingsStore) -> some View {
        modifier(AppearanceBridge(appSettingsStore: appSettingsStore))
    }
}

extension AwAccent {
    init(configAccent: AppearanceConfig.Accent) {
        switch configAccent {
        case .peach: self = .peach
        case .mauve: self = .mauve
        case .sapphire: self = .sapphire
        case .green: self = .green
        }
    }
}

extension AppearanceConfig.Theme {
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .dark: .dark
        case .light: .light
        }
    }
}
