import AppKit
import SwiftUI

/// A plain codable colour. `NSColor`/`Color` are not usefully Codable across archives,
/// and storing components keeps the JSON human-readable and diffable.
struct RGBA: Codable, Equatable {
    var r: Double, g: Double, b: Double, a: Double

    init(r: Double, g: Double, b: Double, a: Double = 1) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }

    /// `0xRRGGBB`
    init(_ hex: UInt32, alpha: Double = 1) {
        self.init(
            r: Double((hex >> 16) & 0xFF) / 255,
            g: Double((hex >> 8) & 0xFF) / 255,
            b: Double(hex & 0xFF) / 255,
            a: alpha
        )
    }

    var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
    var color: Color { Color(nsColor) }

    /// Perceived brightness, WCAG relative luminance.
    var luminance: Double {
        func lin(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    func lightened(_ amount: Double) -> RGBA {
        RGBA(r: r + (1 - r) * amount, g: g + (1 - g) * amount, b: b + (1 - b) * amount, a: a)
    }

    func darkened(_ amount: Double) -> RGBA {
        RGBA(r: r * (1 - amount), g: g * (1 - amount), b: b * (1 - amount), a: a)
    }
}

/// Paper colour + derived ink for one note.
///
/// Ink is *derived*, not stored per character. The text itself carries no
/// `.foregroundColor` attribute by default, so recolouring the paper recolours existing
/// text instead of leaving unreadable black on a dark note. Explicit per-selection colours
/// (set by the user) do get stored, and deliberately win over this.
struct NoteAppearance: Codable, Equatable {
    var name: String
    var paperTop: RGBA
    var paperBottom: RGBA

    /// Whether this paper needs dark-mode vibrancy behind it.
    var isDark: Bool { paperBottom.luminance < 0.18 }

    /// Near-black on light paper (the requested default), near-white on dark paper.
    var ink: RGBA {
        isDark ? RGBA(0xF4F1EA) : RGBA(0x000000)
    }

    /// Slightly softened ink for checkbox outlines, rules and other chrome.
    var chrome: RGBA {
        isDark ? RGBA(0xF4F1EA) : paperBottom.darkened(0.62)
    }

    // Brighter, more chromatic pastels than a literal paper colour would be. The tint sits
    // at partial opacity over a blur, which desaturates it — the swatches have to start
    // livelier than the result you want.
    static let pink = NoteAppearance(name: "Rose", paperTop: RGBA(0xFFC7E0), paperBottom: RGBA(0xFFA8CE))
    static let butter = NoteAppearance(name: "Butter", paperTop: RGBA(0xFFE9A3), paperBottom: RGBA(0xFFD35C))
    static let mint = NoteAppearance(name: "Mint", paperTop: RGBA(0xC3F1DB), paperBottom: RGBA(0x9AE4C4))
    static let sky = NoteAppearance(name: "Sky", paperTop: RGBA(0xC4E5FF), paperBottom: RGBA(0x9BCEFF))
    static let lilac = NoteAppearance(name: "Lilac", paperTop: RGBA(0xE3D3FF), paperBottom: RGBA(0xC7B0FB))
    static let sand = NoteAppearance(name: "Sand", paperTop: RGBA(0xFBE9C8), paperBottom: RGBA(0xF0D5A4))
    static let slate = NoteAppearance(name: "Slate", paperTop: RGBA(0x3A3A42), paperBottom: RGBA(0x2A2A31))

    static let presets: [NoteAppearance] = [pink, butter, mint, sky, lilac, sand, slate]
}
