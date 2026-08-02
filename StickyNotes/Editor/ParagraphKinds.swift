import AppKit

extension NSAttributedString.Key {
    /// `ParagraphKind.rawValue`. Applied across a whole paragraph.
    static let stickyKind = NSAttributedString.Key("stickyKind")
    /// `NSNumber(Bool)` — only meaningful on `.todo` paragraphs.
    static let stickyChecked = NSAttributedString.Key("stickyChecked")
    /// `NSNumber(Int)` — list nesting depth.
    static let stickyIndent = NSAttributedString.Key("stickyIndent")
    /// `NSNumber(Bool)` — the user picked this text colour explicitly, so changing the
    /// paper colour must not overwrite it.
    static let stickyInkOverride = NSAttributedString.Key("stickyInkOverride")
    /// `NSString` UUID — a checklist item's durable identity.
    ///
    /// Assigned when a paragraph first becomes `.todo` and removed when it stops being one.
    /// This is what lets an edited item update the Notion row it already owns instead of
    /// creating a fresh duplicate on every keystroke. Stored as a `String` for the same
    /// reason `stickyKind` is: it archives under secure coding without adding a class to
    /// `NoteStore.allowedTextClasses`.
    static let stickyTodoID = NSAttributedString.Key("stickyTodoID")
}

/// What a paragraph *is*. Deliberately small: four kinds cover a sticky note.
///
/// Bullets and checkboxes are drawn in a gutter by `StickyTextView` rather than inserted as
/// literal characters or `NSTextList`s — `NSTextList` has been broken on macOS since 14
/// (FB14700414), and drawn markers can't be accidentally deleted by the user.
enum ParagraphKind: String, CaseIterable, Sendable {
    case body, h1, bullet, todo

    var isList: Bool { self == .bullet || self == .todo }

    static let gutterWidth: CGFloat = 22
    static let indentWidth: CGFloat = 18
    static let maxIndent = 5

    var font: NSFont {
        switch self {
        case .h1: Typography.font(size: Typography.h1Size, bold: true)
        case .body, .bullet, .todo: Typography.body
        }
    }

    var spacingBefore: CGFloat {
        switch self {
        case .h1: 10
        case .body: 2
        case .bullet, .todo: 1
        }
    }

    func paragraphStyle(indent: Int = 0) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        style.paragraphSpacingBefore = spacingBefore
        style.paragraphSpacing = self == .h1 ? 4 : 2
        if isList {
            // Hanging indent: wrapped lines align under the text, not under the marker.
            let base = CGFloat(indent) * Self.indentWidth
            style.firstLineHeadIndent = base + Self.gutterWidth
            style.headIndent = base + Self.gutterWidth
        }
        return style
    }

    func attributes(indent: Int = 0, ink: NSColor) -> [NSAttributedString.Key: Any] {
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: ink,
            .paragraphStyle: paragraphStyle(indent: indent),
            .stickyKind: rawValue,
        ]
        if indent > 0 { attrs[.stickyIndent] = NSNumber(value: indent) }
        return attrs
    }
}

extension NSAttributedString {
    func kind(at index: Int) -> ParagraphKind {
        guard index >= 0, index < length,
              let raw = attribute(.stickyKind, at: index, effectiveRange: nil) as? String,
              let kind = ParagraphKind(rawValue: raw)
        else { return .body }
        return kind
    }

    func indent(at index: Int) -> Int {
        guard index >= 0, index < length else { return 0 }
        return (attribute(.stickyIndent, at: index, effectiveRange: nil) as? NSNumber)?.intValue ?? 0
    }

    func isChecked(at index: Int) -> Bool {
        guard index >= 0, index < length else { return false }
        return (attribute(.stickyChecked, at: index, effectiveRange: nil) as? NSNumber)?.boolValue ?? false
    }

    func todoID(at index: Int) -> String? {
        guard index >= 0, index < length else { return nil }
        return attribute(.stickyTodoID, at: index, effectiveRange: nil) as? String
    }

    /// Paragraph ranges overlapping `range`, including the paragraph the caret sits in
    /// when `range` is empty.
    func paragraphRanges(intersecting range: NSRange) -> [NSRange] {
        guard length > 0 else { return [] }
        let ns = string as NSString
        var result: [NSRange] = []
        var location = range.location
        let end = max(range.location + range.length, range.location)
        repeat {
            let para = ns.paragraphRange(for: NSRange(location: min(location, length - 1), length: 0))
            result.append(para)
            location = para.location + max(para.length, 1)
        } while location < end
        return result
    }
}
