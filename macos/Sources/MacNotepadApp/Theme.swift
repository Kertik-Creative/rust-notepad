import AppKit

struct NotepadTheme {
    let isDark: Bool
    let editorBg: NSColor
    let gutterBg: NSColor
    let tabActive: NSColor
    let tabHover: NSColor
    let controlHover: NSColor
    let selectionBg: NSColor
    let textPrimary: NSColor
    let textSecondary: NSColor
    let borderHairline: NSColor
    let accent: NSColor
    let bannerBg: NSColor
    let statusBg: NSColor
    let caret: NSColor

    static func current(for appearance: NSAppearance? = nil) -> NotepadTheme {
        let eff = appearance ?? NSApp?.effectiveAppearance ?? NSAppearance(named: .darkAqua)!
        let isDark = eff.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let accent = NSColor.controlAccentColor

        if isDark {
            return NotepadTheme(
                isDark: true,
                editorBg: nsColor(0xFF1E_1E1E),
                gutterBg: nsColor(0xFF24_2424),
                tabActive: nsColor(0xFF2B_2B2B),
                tabHover: nsColor(0x14FF_FFFF),
                controlHover: nsColor(0x18FF_FFFF),
                selectionBg: accent.withAlphaComponent(0.35),
                textPrimary: nsColor(0xFFF3_F3F3),
                textSecondary: nsColor(0xFF9E_9E9E),
                borderHairline: nsColor(0xFF38_3838),
                accent: accent,
                bannerBg: nsColor(0xFF2D_2D30),
                statusBg: nsColor(0xFF25_2526),
                caret: nsColor(0xFFFF_FFFF)
            )
        } else {
            return NotepadTheme(
                isDark: false,
                editorBg: nsColor(0xFFFF_FFFF),
                gutterBg: nsColor(0xFFF7_F7F7),
                tabActive: nsColor(0xFFFF_FFFF),
                tabHover: nsColor(0x0E00_0000),
                controlHover: nsColor(0x1000_0000),
                selectionBg: accent.withAlphaComponent(0.24),
                textPrimary: nsColor(0xFF1A_1A1A),
                textSecondary: nsColor(0xFF66_6666),
                borderHairline: nsColor(0xFFE0_E0E0),
                accent: accent,
                bannerBg: nsColor(0xFFF0_F4F9),
                statusBg: nsColor(0xFFF3_F3F3),
                caret: nsColor(0xFF1A_1A1A)
            )
        }
    }

    private static func nsColor(_ argb: UInt32) -> NSColor {
        let a = CGFloat((argb >> 24) & 0xFF) / 255.0
        let r = CGFloat((argb >> 16) & 0xFF) / 255.0
        let g = CGFloat((argb >> 8) & 0xFF) / 255.0
        let b = CGFloat(argb & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }
}
