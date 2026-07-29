import AppKit
import os

/// Font resolution for note text.
///
/// Two traps are handled here, both confirmed on macOS 26:
///
/// 1. Always use the *family* name ("Times New Roman"), never the PostScript name
///    ("TimesNewRomanPSMT"). The PostScript name identifies one face, and asking
///    `NSFontManager` to bold it silently returns the same font.
/// 2. Times New Roman ships in `/System/Library/Fonts/Supplemental`, which Apple documents
///    as removable. Resolve through a fallback chain rather than assuming it exists.
enum Typography {
    static let bodySize: CGFloat = 16
    static let h1Size: CGFloat = 22

    private static let candidates = ["Times New Roman", "Times", "New York", "Georgia"]

    /// Resolved once at launch. Serif fallbacks in preference order.
    static let family: String = {
        let available = Set(NSFontManager.shared.availableFontFamilies)
        let chosen = candidates.first(where: available.contains) ?? NSFont.systemFont(ofSize: bodySize).familyName ?? "Helvetica"
        if chosen != candidates[0] {
            Logger(subsystem: "com.vidhaan.stickynotes", category: "typography")
                .warning("Times New Roman unavailable; falling back to \(chosen)")
        }
        return chosen
    }()

    static func font(size: CGFloat = bodySize, bold: Bool = false, italic: Bool = false) -> NSFont {
        let base = NSFont(name: family, size: size)
            ?? NSFont.systemFont(ofSize: size)
        var traits: NSFontTraitMask = []
        if bold { traits.insert(.boldFontMask) }
        if italic { traits.insert(.italicFontMask) }
        guard !traits.isEmpty else { return base }
        return NSFontManager.shared.convert(base, toHaveTrait: traits)
    }

    static var body: NSFont { font() }

    /// Families offered in the note menu, filtered to what's actually installed.
    static let menuFamilies: [String] = {
        let available = Set(NSFontManager.shared.availableFontFamilies)
        return ["Times New Roman", "Georgia", "Baskerville", "Iowan Old Style",
                "Helvetica Neue", "Avenir Next", "Menlo"].filter(available.contains)
    }()

    static let menuSizes: [CGFloat] = [11, 12, 14, 16, 18, 20, 24, 32]

    /// Rebuilds a font in a different family, carrying bold/italic across.
    static func reFamily(_ font: NSFont, to family: String) -> NSFont {
        let symbolic = font.fontDescriptor.symbolicTraits
        var mask: NSFontTraitMask = []
        if symbolic.contains(.bold) { mask.insert(.boldFontMask) }
        if symbolic.contains(.italic) { mask.insert(.italicFontMask) }
        let base = NSFont(name: family, size: font.pointSize) ?? font
        return mask.isEmpty ? base : NSFontManager.shared.convert(base, toHaveTrait: mask)
    }

    /// Toggle a trait across the selection.
    ///
    /// macOS `NSTextView` does *not* implement `toggleBoldface:` or `toggleItalics:` —
    /// those are UIKit responder actions. `underline:`, `changeColor:`, `alignLeft:` and
    /// friends do exist and are wired directly; bold and italic need this.
    static func toggleTrait(_ trait: NSFontTraitMask, in textView: NSTextView) {
        guard let storage = textView.textStorage else { return }
        let range = textView.selectedRange()
        let manager = NSFontManager.shared

        guard range.length > 0 else {
            // No selection: flip the typing attributes so the next characters pick it up.
            let current = (textView.typingAttributes[.font] as? NSFont) ?? body
            let isOn = manager.traits(of: current).contains(trait)
            textView.typingAttributes[.font] = isOn
                ? manager.convert(current, toNotHaveTrait: trait)
                : manager.convert(current, toHaveTrait: trait)
            return
        }

        // Decide once for the whole selection so a mixed run toggles uniformly on,
        // rather than each run flipping independently.
        let firstFont = (storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont) ?? body
        let turningOff = manager.traits(of: firstFont).contains(trait)

        textView.shouldChangeText(in: range, replacementString: nil)
        storage.beginEditing()
        storage.enumerateAttribute(.font, in: range, options: []) { value, sub, _ in
            let font = (value as? NSFont) ?? body
            storage.addAttribute(
                .font,
                value: turningOff
                    ? manager.convert(font, toNotHaveTrait: trait)
                    : manager.convert(font, toHaveTrait: trait),
                range: sub)
        }
        storage.endEditing()
        textView.didChangeText()
    }
}
