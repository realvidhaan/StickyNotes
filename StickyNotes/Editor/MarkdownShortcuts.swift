import Foundation

/// Prefixes that convert a paragraph as you type, the way every modern editor does.
///
/// Pure and exact: the prefix passed in is the text from the paragraph's start to the
/// caret, so `"#x"` or a bare `"-"` can never match — only a complete marker plus its space.
enum MarkdownShortcuts {
    struct Match: Equatable {
        let kind: ParagraphKind
        let checked: Bool
    }

    static func match(_ prefix: String) -> Match? {
        switch prefix {
        case "# ", "## ", "### ":
            return Match(kind: .h1, checked: false)
        case "- ", "* ", "+ ":
            return Match(kind: .bullet, checked: false)
        case "[] ", "[ ] ":
            return Match(kind: .todo, checked: false)
        case "[x] ", "[X] ":
            return Match(kind: .todo, checked: true)
        default:
            return nil
        }
    }
}
