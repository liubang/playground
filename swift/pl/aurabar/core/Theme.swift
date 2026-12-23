import AppKit
import SwiftUI

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
        )
    }

    /// "#RRGGBB" or "RRGGBB"; nil on malformed input.
    init?(hexString: String) {
        var string = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        if string.hasPrefix("#") {
            string.removeFirst()
        }
        guard string.count == 6, let value = UInt32(string, radix: 16) else { return nil }
        self.init(hex: value)
    }

    /// #RRGGBB in the sRGB space, for persisting a picked Color. nil
    /// when the color can't be resolved (e.g. a semantic/system color
    /// without a fixed RGB value).
    static func hexString(of color: Color) -> String? {
        guard let resolved = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return String(
            format: "#%02X%02X%02X",
            Int((red * 255).rounded()),
            Int((green * 255).rounded()),
            Int((blue * 255).rounded()),
        )
    }
}

/// Shared contrast math for small text, chart marks and calendar selection.
struct PaletteContrast {
    private let backgrounds: [Float]
    private let environment: EnvironmentValues

    init(against surfaces: [Color]) {
        let environment = EnvironmentValues()
        self.environment = environment
        backgrounds = surfaces.map { Self.luminance($0.resolve(in: environment)) }
    }

    func text(_ color: Color) -> Color {
        adjusted(color, ratio: 4.5)
    }

    func mark(_ color: Color) -> Color {
        // Leave a little headroom for antialiasing on thin strokes.
        adjusted(color, ratio: 3.2)
    }

    private func adjusted(_ color: Color, ratio: Float) -> Color {
        let foreground = color.resolve(in: environment)
        guard contrast(foreground) < ratio else { return color }
        let black = Color.black.resolve(in: environment)
        let white = Color.white.resolve(in: environment)
        let darken = contrast(black) > contrast(white)
        var start = foreground
        var end = darken ? black : white
        let peak = max(foreground.linearRed, foreground.linearGreen, foreground.linearBlue)
        if !darken, peak > 0, peak < 1 {
            // Raise luminance at constant linear RGB proportions first. Mix in
            // white only if the brightest in-gamut shade still cannot pass.
            var vivid = foreground
            vivid.linearRed /= peak
            vivid.linearGreen /= peak
            vivid.linearBlue /= peak
            if contrast(vivid) >= ratio {
                end = vivid
            } else {
                start = vivid
            }
        }
        var low: Float = 0
        var high: Float = 1
        for _ in 0 ..< 12 {
            let middle = (low + high) / 2
            if contrast(Self.blend(start, toward: end, by: middle)) >= ratio {
                high = middle
            } else {
                low = middle
            }
        }
        return Color(Self.blend(start, toward: end, by: high))
    }

    func contrast(_ color: Color.Resolved) -> Float {
        Self.contrast(color, against: backgrounds)
    }

    static func blend(_ color: Color.Resolved, toward target: Color.Resolved, by fraction: Float) -> Color.Resolved {
        var result = color
        result.linearRed += (target.linearRed - color.linearRed) * fraction
        result.linearGreen += (target.linearGreen - color.linearGreen) * fraction
        result.linearBlue += (target.linearBlue - color.linearBlue) * fraction
        return result
    }

    static func blend(_ color: Color, toward target: Color, by fraction: Float) -> Color {
        let environment = EnvironmentValues()
        return Color(blend(color.resolve(in: environment), toward: target.resolve(in: environment), by: fraction))
    }

    /// Channel-wise bounds cover every gradient stop and both encoded- and
    /// linear-sRGB alpha compositing. The latter is always the brighter mix.
    struct SurfaceBounds {
        var darkest: Color.Resolved
        var lightest: Color.Resolved

        var colors: [Color] {
            [Color(darkest), Color(lightest)]
        }

        func tinted(from start: Color, to end: Color, opacity: Double) -> Self {
            let environment = EnvironmentValues()
            let first = start.resolve(in: environment)
            let last = end.resolve(in: environment)
            let alpha = Float(opacity)
            var lower = darkest
            lower.red += (min(first.red, last.red) - darkest.red) * alpha
            lower.green += (min(first.green, last.green) - darkest.green) * alpha
            lower.blue += (min(first.blue, last.blue) - darkest.blue) * alpha
            var upper = lightest
            upper.linearRed += (max(first.linearRed, last.linearRed) - lightest.linearRed) * alpha
            upper.linearGreen += (max(first.linearGreen, last.linearGreen) - lightest.linearGreen) * alpha
            upper.linearBlue += (max(first.linearBlue, last.linearBlue) - lightest.linearBlue) * alpha
            return Self(darkest: lower, lightest: upper)
        }
    }

    static func luminance(_ color: Color.Resolved) -> Float {
        0.2126 * color.linearRed + 0.7152 * color.linearGreen + 0.0722 * color.linearBlue
    }

    static func contrast(_ color: Color.Resolved, against backgrounds: [Float]) -> Float {
        let foreground = luminance(color)
        guard !backgrounds.isEmpty else { return 1 }
        return backgrounds.reduce(.infinity) { minimum, background in
            min(minimum, (max(foreground, background) + 0.05) / (min(foreground, background) + 0.05))
        }
    }
}

/// The accent-color override persisted by the settings UI. An empty
/// string means "theme default". Top-level views subscribe the key via
/// @AppStorage and pass the parsed color explicitly into
/// ThemePreference.theme(for:kind:accentOverride:) — keeping the
/// dependency visible in the call signature rather than hidden in a
/// UserDefaults read.
enum AccentColor {
    static let key = "accentColorHex"
}

/// Semantic inks and derived surfaces for Aura and the bundled community
/// schemes, following the system appearance or pinned to either side.
///
/// Color language: teal marks "today"/accent, red marks statutory rest
/// days and errors, yellow marks warnings (shifted workdays, the sun),
/// orange is a warm highlight, green marks success, aqua marks cold/wet —
/// "colors say what kind of day it is".
struct Theme: Sendable, Equatable {
    var background: Color
    var cardBackground: Color
    var cardBorder: Color
    var textPrimary: Color
    var textSecondary: Color
    /// Teal — primary accent: today, selection, interactive highlights.
    var accent: Color
    /// Red — rest days, errors, destructive actions.
    var rest: Color
    /// Yellow — shifted workdays, warnings, sunshine.
    var warning: Color
    /// Orange — warm highlight.
    var orange: Color
    /// Green — success feedback.
    var ok: Color
    /// Aqua — cold/wet accent (snow, sleet).
    var aqua: Color

    private struct TextSeeds: Equatable, Sendable {
        let primary: Color
        let secondary: Color
    }

    private var textSeeds: TextSeeds?

    var textPrimarySeed: Color {
        textSeeds?.primary ?? textPrimary
    }

    var textSecondarySeed: Color {
        textSeeds?.secondary ?? textSecondary
    }

    var rule: Color {
        cardBorder.opacity(0.75)
    }

    var isDark: Bool {
        PaletteContrast.luminance(background.resolve(in: EnvironmentValues())) < 0.3
    }

    var panelHighlight: Color {
        let base = PaletteContrast.blend(background, toward: cardBackground, by: 0.55)
        return PaletteContrast.blend(base, toward: accent, by: isDark ? 0.045 : 0.08)
    }

    var cardHighlight: Color {
        PaletteContrast.blend(cardBackground, toward: .white, by: isDark ? 0.018 : 0.32)
    }

    var insetSurface: Color {
        PaletteContrast.blend(cardBackground, toward: .black, by: isDark ? 0.26 : 0.055)
    }

    var track: Color {
        // Opaque so a gauge has the same track under both card finishes.
        PaletteContrast.blend(insetSurface, toward: textPrimary, by: isDark ? 0.065 : 0.12)
    }

    func badgeFill(_ color: Color) -> Color {
        PaletteContrast.blend(insetSurface, toward: color, by: isDark ? 0.11 : 0.13)
    }

    func textInk(_ color: Color, on surface: Color? = nil) -> Color {
        PaletteContrast(against: surface.map { [$0] } ?? inkSurfaces).text(color)
    }

    func markInk(_ color: Color, on surface: Color? = nil) -> Color {
        PaletteContrast(against: surface.map { [$0] } ?? inkSurfaces).mark(color)
    }

    func gaugeInk(_ color: Color) -> Color {
        PaletteContrast(against: cardSurfaces(over: materialPanel) + [track]).mark(color)
    }

    private var chartFillOpacity: Double {
        isDark ? 0.20 : 0.16
    }

    func chartFill(_ color: Color) -> Gradient {
        Gradient(stops: [
            .init(color: color.opacity(chartFillOpacity), location: 0),
            .init(color: color.opacity(0.075), location: 0.55),
            .init(color: color.opacity(0.015), location: 1),
        ])
    }

    func chartInk(_ color: Color, over fill: Color?) -> (mark: Color, line: Gradient) {
        var surfaces = [insetSurface]
        if let fill {
            let well = insetSurface.resolve(in: EnvironmentValues())
            surfaces += PaletteContrast.SurfaceBounds(darkest: well, lightest: well)
                .tinted(from: fill, to: fill, opacity: chartFillOpacity).colors
        }
        let contrast = PaletteContrast(against: surfaces)
        let mark = contrast.mark(color)
        let soft = contrast.mark(PaletteContrast.blend(color, toward: insetSurface, by: 0.18))
        return (mark, Gradient(colors: [soft, mark]))
    }

    private var materialPanel: PaletteContrast.SurfaceBounds {
        materialPanel(for: .highlighted)
    }

    private func materialPanel(for style: PanelBackdropStyle) -> PaletteContrast.SurfaceBounds {
        // The native popover is pinned to Dark Aqua for dark themes. For
        // light paper also allow a dark patch behind the more opaque tint.
        let environment = EnvironmentValues()
        let dark = isDark
        let backdrop = PaletteContrast.SurfaceBounds(
            darkest: (dark || style == .paper ? .black : Color(hex: 0xA6A6A6)).resolve(in: environment),
            lightest: (dark ? Color(hex: 0x666666) : .white).resolve(in: environment),
        )
        return backdrop.tinted(
            from: style.highlight(in: self) ?? background,
            to: background,
            opacity: PanelSurface.material.tintOpacity(isDark: dark, backdrop: style),
        )
    }

    /// Surfaces behind content drawn directly on the panel, without card or hover fills.
    func panelInkSurfaces(for style: PanelBackdropStyle) -> [Color] {
        [background] + (style.highlight(in: self).map { [$0] } ?? []) + materialPanel(for: style).colors
    }

    private func cardSurfaces(over panel: PaletteContrast.SurfaceBounds) -> [Color] {
        let card = panel.tinted(from: cardHighlight, to: cardBackground, opacity: PanelSurface.material.cardOpacity)
        return [cardBackground, cardHighlight] + card.colors
    }

    /// Consider both finishes so toggling transparency doesn't recolor text.
    var inkSurfaces: [Color] {
        let panel = materialPanel
        return [background, panelHighlight, insetSurface] + panel.colors + cardSurfaces(over: panel)
    }

    /// Keep the original text colors so a panel can resolve them against its
    /// own surface instead of inheriting adjustments for the generic glass cards.
    fileprivate func withReadableText() -> Self {
        let contrast = PaletteContrast(against: inkSurfaces)
        var theme = self
        theme.textSeeds = TextSeeds(primary: textPrimarySeed, secondary: textSecondarySeed)
        theme.textPrimary = contrast.text(textPrimarySeed)
        theme.textSecondary = contrast.text(textSecondarySeed)
        return theme
    }

    /// Everforest Dark Hard (bg0 #272E33 shell, elevated bg1 #2E383C cards, grey2 #9DA9A0 crisp secondary ink).
    static let dark = Theme(
        background: Color(hex: 0x272E33),
        cardBackground: Color(hex: 0x2E383C),
        cardBorder: Color(hex: 0x414B50),
        textPrimary: Color(hex: 0xD3C6AA),
        textSecondary: Color(hex: 0x9DA9A0),
        accent: Color(hex: 0xA7C080),
        rest: Color(hex: 0xE67E80),
        warning: Color(hex: 0xDBBC7F),
        orange: Color(hex: 0xE69875),
        ok: Color(hex: 0xA7C080),
        aqua: Color(hex: 0x83C092),
    )

    /// Everforest Light Hard (warm bg_dim #F2EFDF shell, elevated bg0 #FFFBEF cream cards, #8DA101 olive-sage).
    static let light = Theme(
        background: Color(hex: 0xF2EFDF),
        cardBackground: Color(hex: 0xFFFBEF),
        cardBorder: Color(hex: 0xE0DCC7),
        textPrimary: Color(hex: 0x5C6A72),
        textSecondary: Color(hex: 0x829181),
        accent: Color(hex: 0x8DA101),
        rest: Color(hex: 0xF85552),
        warning: Color(hex: 0xDFA000),
        orange: Color(hex: 0xF57D26),
        ok: Color(hex: 0x8DA101),
        aqua: Color(hex: 0x35A77C),
    )
}

// MARK: - Bundled palettes

/// Bundled color schemes, mapped onto the same 11 semantic
/// slots the UI uses. Mapping is judgment, not transcription: an
/// "accent" in another palette's language may not be its headline
/// color (e.g. Catppuccin's signature is mauve, not its teal).
///
/// Sources (all MIT): everforest-vim, catppuccin, tokyonight.nvim,
/// nordtheme, solarized, dracula, material-theme.
extension Theme {
    /// Cool slate, periwinkle and mint against a deep blue neutral.
    static let auraDark = Theme(
        background: Color(hex: 0x171D2B),
        cardBackground: Color(hex: 0x222B3B),
        cardBorder: Color(hex: 0x46536A),
        textPrimary: Color(hex: 0xF2F5FC),
        textSecondary: Color(hex: 0xB6C3D8),
        accent: Color(hex: 0xAABEFF),
        rest: Color(hex: 0xFF9FAE),
        warning: Color(hex: 0xF4CC85),
        orange: Color(hex: 0xF3B38D),
        ok: Color(hex: 0x94D6B2),
        aqua: Color(hex: 0x88D6E7),
    )

    /// A cool pearl backdrop with high-contrast inks, not a washed-out dark palette.
    static let auraLight = Theme(
        background: Color(hex: 0xEDF1F8),
        cardBackground: Color(hex: 0xFAFCFF),
        cardBorder: Color(hex: 0xC3CEDF),
        textPrimary: Color(hex: 0x1A2335),
        textSecondary: Color(hex: 0x505D71),
        accent: Color(hex: 0x3E55AF),
        rest: Color(hex: 0x9D3456),
        warning: Color(hex: 0x805316),
        orange: Color(hex: 0x9A482D),
        ok: Color(hex: 0x236851),
        aqua: Color(hex: 0x146C85),
    )

    /// Catppuccin Mocha.
    static let catppuccinDark = Theme(
        background: Color(hex: 0x1E1E2E),
        cardBackground: Color(hex: 0x313244),
        cardBorder: Color(hex: 0x45475A),
        textPrimary: Color(hex: 0xCDD6F4),
        textSecondary: Color(hex: 0xA6ADC8),
        accent: Color(hex: 0xCBA6F7), // mauve — the palette's signature
        rest: Color(hex: 0xF38BA8),
        warning: Color(hex: 0xF9E2AF),
        orange: Color(hex: 0xFAB387),
        ok: Color(hex: 0xA6E3A1),
        aqua: Color(hex: 0x89DCEB),
    )

    /// Catppuccin Latte.
    static let catppuccinLight = Theme(
        background: Color(hex: 0xEFF1F5),
        cardBackground: Color(hex: 0xE6E9EF),
        cardBorder: Color(hex: 0xBCC0CC),
        textPrimary: Color(hex: 0x4C4F69),
        textSecondary: Color(hex: 0x6C6F85),
        accent: Color(hex: 0x8839EF),
        rest: Color(hex: 0xD20F39),
        warning: Color(hex: 0xDF8E1D),
        orange: Color(hex: 0xFE640B),
        ok: Color(hex: 0x40A02B),
        aqua: Color(hex: 0x04A5E5),
    )

    /// Tokyo Night.
    static let tokyoNightDark = Theme(
        background: Color(hex: 0x1A1B26),
        cardBackground: Color(hex: 0x24283B),
        cardBorder: Color(hex: 0x414868),
        textPrimary: Color(hex: 0xC0CAF5),
        textSecondary: Color(hex: 0x565F89),
        accent: Color(hex: 0x7AA2F7),
        rest: Color(hex: 0xF7768E),
        warning: Color(hex: 0xE0AF68),
        orange: Color(hex: 0xFF9E64),
        ok: Color(hex: 0x9ECE6A),
        aqua: Color(hex: 0x73DACA),
    )

    /// Tokyo Night Day.
    static let tokyoNightLight = Theme(
        background: Color(hex: 0xE1E2E7),
        cardBackground: Color(hex: 0xD0D5E3),
        cardBorder: Color(hex: 0xA8AECB),
        textPrimary: Color(hex: 0x3760BF),
        textSecondary: Color(hex: 0x6172B0),
        accent: Color(hex: 0x2E7DE9),
        rest: Color(hex: 0xF52A65),
        warning: Color(hex: 0x8C6C3E),
        orange: Color(hex: 0xB15C00),
        ok: Color(hex: 0x587539),
        aqua: Color(hex: 0x007197),
    )

    /// Nord (dark only — the palette has no official light variant;
    /// the secondary text is hand-tuned between nord3 and nord4).
    static let nordDark = Theme(
        background: Color(hex: 0x2E3440),
        cardBackground: Color(hex: 0x3B4252),
        cardBorder: Color(hex: 0x4C566A),
        textPrimary: Color(hex: 0xD8DEE9),
        textSecondary: Color(hex: 0x8C9BAB),
        accent: Color(hex: 0x88C0D0),
        rest: Color(hex: 0xBF616A),
        warning: Color(hex: 0xEBCB8B),
        orange: Color(hex: 0xD08770),
        ok: Color(hex: 0xA3BE8C),
        aqua: Color(hex: 0x8FBCBB),
    )

    /// Solarized Dark.
    static let solarizedDark = Theme(
        background: Color(hex: 0x002B36),
        cardBackground: Color(hex: 0x073642),
        cardBorder: Color(hex: 0x124150),
        textPrimary: Color(hex: 0x93A1A1),
        textSecondary: Color(hex: 0x586E75),
        accent: Color(hex: 0x268BD2),
        rest: Color(hex: 0xDC322F),
        warning: Color(hex: 0xB58900),
        orange: Color(hex: 0xCB4B16),
        ok: Color(hex: 0x859900),
        aqua: Color(hex: 0x2AA198),
    )

    /// Solarized Light.
    static let solarizedLight = Theme(
        background: Color(hex: 0xFDF6E3),
        cardBackground: Color(hex: 0xEEE8D5),
        cardBorder: Color(hex: 0xE0DCC7),
        textPrimary: Color(hex: 0x657B83),
        textSecondary: Color(hex: 0x93A1A1),
        accent: Color(hex: 0x268BD2),
        rest: Color(hex: 0xDC322F),
        warning: Color(hex: 0xB58900),
        orange: Color(hex: 0xCB4B16),
        ok: Color(hex: 0x859900),
        aqua: Color(hex: 0x2AA198),
    )

    /// Dracula (dark only, the palette's identity).
    static let draculaDark = Theme(
        background: Color(hex: 0x282A36),
        cardBackground: Color(hex: 0x44475A),
        cardBorder: Color(hex: 0x6272A4),
        textPrimary: Color(hex: 0xF8F8F2),
        textSecondary: Color(hex: 0x6272A4),
        accent: Color(hex: 0xBD93F9),
        rest: Color(hex: 0xFF5555),
        warning: Color(hex: 0xF1FA8C),
        orange: Color(hex: 0xFFB86C),
        ok: Color(hex: 0x50FA7B),
        aqua: Color(hex: 0x8BE9FD),
    )

    /// Material Ocean.
    static let materialDark = Theme(
        background: Color(hex: 0x0F111A),
        cardBackground: Color(hex: 0x1B1E2B),
        cardBorder: Color(hex: 0x2D3140),
        textPrimary: Color(hex: 0xA6ACCD),
        textSecondary: Color(hex: 0x676E95),
        accent: Color(hex: 0x82AAFF),
        rest: Color(hex: 0xFF5370),
        warning: Color(hex: 0xFFCB6B),
        orange: Color(hex: 0xF78C6C),
        ok: Color(hex: 0xC3E88D),
        aqua: Color(hex: 0x89DDFF),
    )

    /// Material Lighter.
    static let materialLight = Theme(
        background: Color(hex: 0xFAFAFA),
        cardBackground: Color(hex: 0xF0F0F0),
        cardBorder: Color(hex: 0xDFE4EA),
        textPrimary: Color(hex: 0x546E7A),
        textSecondary: Color(hex: 0x90A4AE),
        accent: Color(hex: 0x6182B8),
        rest: Color(hex: 0xE53935),
        warning: Color(hex: 0xF6A434),
        orange: Color(hex: 0xF76D47),
        ok: Color(hex: 0x91B859),
        aqua: Color(hex: 0x39ADB5),
    )
}

/// A bundled palette family, picked independently from the appearance
/// preference (accent color language). Each kind carries a dark
/// variant; kinds without an official light palette (Nord, Dracula)
/// fall back to their dark variant for a light-appearance request —
/// an honest dark theme beats an invented light one.
enum ThemeKind: String, CaseIterable, Sendable {
    case everforest
    case aura
    case catppuccin
    case tokyoNight
    case nord
    case solarized
    case dracula
    case material

    /// UserDefaults key; every popover subscribes it for re-rendering.
    static let key = "themeKind"
    static let defaultKind: Self = .everforest

    var label: String {
        switch self {
        case .aura: "Aura"
        case .everforest: "Everforest"
        case .catppuccin: "Catppuccin"
        case .tokyoNight: "Tokyo Night"
        case .nord: "Nord"
        case .solarized: "Solarized"
        case .dracula: "Dracula"
        case .material: "Material"
        }
    }

    var darkTheme: Theme {
        switch self {
        case .aura: .auraDark
        case .everforest: .dark
        case .catppuccin: .catppuccinDark
        case .tokyoNight: .tokyoNightDark
        case .nord: .nordDark
        case .solarized: .solarizedDark
        case .dracula: .draculaDark
        case .material: .materialDark
        }
    }

    /// nil for kinds with no official light palette.
    var lightTheme: Theme? {
        switch self {
        case .aura: .auraLight
        case .everforest: .light
        case .catppuccin: .catppuccinLight
        case .tokyoNight: .tokyoNightLight
        case .nord, .dracula: nil
        case .solarized: .solarizedLight
        case .material: .materialLight
        }
    }
}

/// User-selectable theme mode, persisted via @AppStorage. The key is shared
/// by every module's popover so they always switch together.
enum ThemePreference: String, CaseIterable, Sendable {
    case system
    case dark
    case light

    static let key = "themePreference"
    static let defaultPreference: Self = .dark

    var label: String {
        switch self {
        case .system: "跟随系统"
        case .dark: "深色"
        case .light: "浅色"
        }
    }

    /// The 11-slot palette for `appearance`, with the user's accent
    /// override applied on top. Callers subscribe each @AppStorage key
    /// that feeds it (preference, kind, accent) so the popovers
    /// re-render on change.
    func theme(for systemColorScheme: ColorScheme, kind: ThemeKind, accentOverride: Color?) -> Theme {
        let scheme = pinnedColorScheme(for: kind) ?? systemColorScheme
        var theme = scheme == .dark ? kind.darkTheme : (kind.lightTheme ?? kind.darkTheme)
        if let accentOverride {
            theme.accent = accentOverride
        }
        return theme.withReadableText()
    }

    /// Keep the native controls on the same side as the resolved palette.
    func pinnedColorScheme(for kind: ThemeKind) -> ColorScheme? {
        guard kind.lightTheme != nil else { return .dark }
        return switch self {
        case .dark: .dark
        case .light: .light
        case .system: nil
        }
    }
}

extension EnvironmentValues {
    @Entry var theme: Theme = ThemeKind.defaultKind.darkTheme.withReadableText()
    @Entry var systemColorScheme: ColorScheme = .light
}

/// Read the application's appearance, not a window's pinned appearance.
@MainActor
private final class SystemAppearance: ObservableObject {
    static let shared = SystemAppearance()

    @Published private(set) var colorScheme: ColorScheme
    private var observation: NSKeyValueObservation?

    private init() {
        colorScheme = Self.currentColorScheme
        observation = NSApplication.shared.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let scheme = Self.currentColorScheme
                if colorScheme != scheme {
                    colorScheme = scheme
                }
            }
        }
    }

    private static var currentColorScheme: ColorScheme {
        NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }
}

/// Resolves appearance at the window boundary; embedded detail pages and
/// previews consume the same theme instead of subscribing to it again.
struct ThemedAppearance: ViewModifier {
    @AppStorage(ThemePreference.key) private var preference = ThemePreference.defaultPreference
    @AppStorage(ThemeKind.key) private var kind = ThemeKind.defaultKind
    @AppStorage(AccentColor.key) private var accentHex = ""
    @AppStorage(PanelSurface.key) private var surfaceRaw = PanelSurface.material.rawValue
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject private var system = SystemAppearance.shared
    private let onColorSchemeChange: ((ColorScheme) -> Void)?

    init(onColorSchemeChange: ((ColorScheme) -> Void)? = nil) {
        self.onColorSchemeChange = onColorSchemeChange
    }

    func body(content: Content) -> some View {
        let pinnedScheme = preference.pinnedColorScheme(for: kind)
        let resolvedScheme = pinnedScheme ?? system.colorScheme
        let theme = preference.theme(for: system.colorScheme, kind: kind, accentOverride: Color(hexString: accentHex))
        let surface = (PanelSurface(rawValue: surfaceRaw) ?? .material).effective(reduceTransparency: reduceTransparency)
        content
            .foregroundStyle(theme.textPrimary)
            .tint(theme.markInk(theme.accent))
            .environment(\.theme, theme)
            .environment(\.panelSurface, surface)
            .environment(\.systemColorScheme, system.colorScheme)
            .preferredColorScheme(pinnedScheme)
            .onChange(of: resolvedScheme, initial: true) { _, scheme in
                onColorSchemeChange?(scheme)
            }
    }
}
