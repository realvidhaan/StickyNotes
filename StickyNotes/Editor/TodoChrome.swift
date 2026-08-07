import AppKit

/// The look of the three inline checklist tokens.
///
/// Kept muted on purpose. Notion's own select colours are pastel washes rather than the
/// saturated pills a web app would use, and a sticky note is a piece of paper — a loud chip
/// on translucent glass reads as a foreign object pasted on top of the note. The colour
/// carries the meaning; the ink stays the star.
enum TodoChrome {

    struct Chip {
        let fill: NSColor
        let text: NSColor
    }

    /// Mention-blue, the way a handle reads on Twitter or Instagram — recognisable at a
    /// glance without shouting.
    static func tag(on paper: NoteAppearance) -> Chip {
        paper.isDark
            ? Chip(fill: NSColor(srgbRed: 0.44, green: 0.71, blue: 1.00, alpha: 0.22),
                   text: NSColor(srgbRed: 0.69, green: 0.84, blue: 1.00, alpha: 1.00))
            : Chip(fill: NSColor(srgbRed: 0.11, green: 0.44, blue: 0.77, alpha: 0.15),
                   text: NSColor(srgbRed: 0.06, green: 0.31, blue: 0.57, alpha: 1.00))
    }

    /// Neutral until it matters. Red only once something is actually late, which is the
    /// convention Notion itself uses for an overdue date.
    static func due(on paper: NoteAppearance, overdue: Bool) -> Chip {
        switch (paper.isDark, overdue) {
        case (false, false):
            Chip(fill: NSColor(srgbRed: 0.20, green: 0.20, blue: 0.22, alpha: 0.10),
                 text: NSColor(srgbRed: 0.24, green: 0.25, blue: 0.28, alpha: 1.00))
        case (false, true):
            Chip(fill: NSColor(srgbRed: 0.77, green: 0.20, blue: 0.11, alpha: 0.16),
                 text: NSColor(srgbRed: 0.64, green: 0.16, blue: 0.09, alpha: 1.00))
        case (true, false):
            Chip(fill: NSColor(srgbRed: 0.96, green: 0.95, blue: 0.92, alpha: 0.16),
                 text: NSColor(srgbRed: 0.85, green: 0.84, blue: 0.81, alpha: 1.00))
        case (true, true):
            Chip(fill: NSColor(srgbRed: 1.00, green: 0.45, blue: 0.35, alpha: 0.24),
                 text: NSColor(srgbRed: 1.00, green: 0.68, blue: 0.60, alpha: 1.00))
        }
    }

    /// Green/amber/red, matching the colours already seeded on the Notion side — a pastel
    /// wash of the same hue behind full-strength text, the same formula as `tag`/`due`.
    static func effort(_ effort: TodoEffort, on paper: NoteAppearance) -> Chip {
        let text: NSColor
        switch (effort, paper.isDark) {
        case (.easy, false):  text = NSColor(srgbRed: 0.12, green: 0.45, blue: 0.27, alpha: 1)
        case (.easy, true):   text = NSColor(srgbRed: 0.46, green: 0.82, blue: 0.58, alpha: 1)
        case (.medium, false): text = NSColor(srgbRed: 0.78, green: 0.48, blue: 0.09, alpha: 1)
        case (.medium, true):  text = NSColor(srgbRed: 1.00, green: 0.72, blue: 0.32, alpha: 1)
        case (.hard, false):   text = NSColor(srgbRed: 0.74, green: 0.17, blue: 0.10, alpha: 1)
        case (.hard, true):    text = NSColor(srgbRed: 1.00, green: 0.48, blue: 0.40, alpha: 1)
        }
        return Chip(fill: text.withAlphaComponent(paper.isDark ? 0.24 : 0.14), text: text)
    }

    static func priority(_ priority: TodoPriority, on paper: NoteAppearance) -> NSColor {
        switch (priority, paper.isDark) {
        case (.low, false):    NSColor(srgbRed: 0.42, green: 0.44, blue: 0.48, alpha: 1)
        case (.low, true):     NSColor(srgbRed: 0.68, green: 0.70, blue: 0.74, alpha: 1)
        case (.medium, false): NSColor(srgbRed: 0.78, green: 0.48, blue: 0.09, alpha: 1)
        case (.medium, true):  NSColor(srgbRed: 1.00, green: 0.72, blue: 0.32, alpha: 1)
        case (.high, false):   NSColor(srgbRed: 0.74, green: 0.17, blue: 0.10, alpha: 1)
        case (.high, true):    NSColor(srgbRed: 1.00, green: 0.48, blue: 0.40, alpha: 1)
        }
    }

    static let chipRadius: CGFloat = 4.5

    // MARK: - Glyphs

    /// SF Symbols rather than an emoji: an emoji would drag in its own colour, its own
    /// baseline and its own idea of the font. A symbol inherits the weight of the ink.
    static func calendarGlyph(tinted color: NSColor) -> NSImage? {
        symbol("calendar", tinted: color)
    }

    /// Notion's own reminder mark, drawn the same way as the calendar glyph — same size,
    /// same tinting — so the two read as one family of chip rather than two different ones.
    static func alarmGlyph(tinted color: NSColor) -> NSImage? {
        symbol("alarm", tinted: color)
    }

    private nonisolated(unsafe) static var cache: [String: NSImage] = [:]

    private static func symbol(_ name: String, tinted color: NSColor) -> NSImage? {
        let key = "\(name)-\(color.hashValue)"
        if let cached = cache[key] { return cached }

        let configuration = NSImage.SymbolConfiguration(pointSize: 9, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        else { return nil }

        cache[key] = image
        return image
    }
}
