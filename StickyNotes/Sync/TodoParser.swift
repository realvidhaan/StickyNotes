import AppKit
import Foundation

/// A checklist item resolved into exactly what Notion needs, and nothing else.
struct ParsedTodo: Equatable, Identifiable {
    let id: String
    let title: String
    let checked: Bool
    let category: String
    let due: Date?
    let priority: TodoPriority?
    let effort: TodoEffort?
    /// The note this was typed in. Kept separate from `category` so re-tagging an item
    /// (`@long term:`) never loses track of where it actually lives.
    let sourceNote: String
    let noteID: UUID

    /// Day-granular form of `due`, which is both what Notion is sent and what the sync
    /// state remembers — comparing formatted days keeps a time-of-day difference from
    /// looking like a change worth pushing.
    var dueDay: String? { due.map(ParsedTodo.dayFormatter.string(from:)) }

    static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}

/// Walks a note's rich text and pulls out its checklist items.
///
/// Pure and synchronous — no I/O, no network, no layout. That matters because it runs on
/// every debounced edit *and* every time the menu bar wants a due list.
enum TodoParser {

    static func todos(in text: NSAttributedString, note: Note) -> [ParsedTodo] {
        guard text.length > 0 else { return [] }
        let noteTitle = note.title.isEmpty ? "Untitled note" : note.title
        let defaultCategory = header(in: text) ?? "To-do"
        let string = text.string as NSString
        var results: [ParsedTodo] = []

        for paragraph in text.paragraphRanges(intersecting: NSRange(location: 0, length: text.length)) {
            guard text.kind(at: paragraph.location) == .todo else { continue }
            // An id-less todo can only be one the backfill hasn't reached yet. Skipping is
            // right: syncing it without an id would create a duplicate row on every edit.
            guard let id = text.todoID(at: paragraph.location) else { continue }

            let raw = string.substring(with: paragraph).trimmingCharacters(in: .newlines)
            let line = TodoSyntax.parse(raw)
            guard !line.title.isEmpty else { continue }

            results.append(ParsedTodo(
                id: id,
                title: line.title,
                checked: text.isChecked(at: paragraph.location),
                category: line.category ?? defaultCategory,
                due: line.due,
                priority: line.priority,
                effort: line.effort,
                sourceNote: noteTitle,
                noteID: note.id))
        }
        return results
    }

    /// The note's own header: its first non-blank paragraph, but only when that paragraph
    /// isn't itself a checklist item and isn't just a generic "this is a to-do list" label
    /// ("To-do", "Todo List", "TO-DOS"). A note that opens with `[] hi` has no header of
    /// its own — just its first task — so the category stays the plain "To-do" default
    /// rather than becoming "hi". Reading `.stickyKind` off the rich text is what tells the
    /// two cases apart; a note's plain-text title alone can't.
    private static func header(in text: NSAttributedString) -> String? {
        let ns = text.string as NSString
        for paragraph in text.paragraphRanges(intersecting: NSRange(location: 0, length: text.length)) {
            let content = ns.substring(with: paragraph).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { continue }
            guard text.kind(at: paragraph.location) != .todo else { return nil }
            return isGenericTodoTitle(content) ? nil : content
        }
        return nil
    }

    private static func isGenericTodoTitle(_ title: String) -> Bool {
        let normalized = title.lowercased().filter(\.isLetter)
        return ["todo", "todos", "todolist", "todoslist"].contains(normalized)
    }

    /// Gives an id to any `.todo` paragraph that predates this feature.
    ///
    /// Without this, checklist items written by an older build would never sync: ticking a
    /// box doesn't route through `setKind`, so nothing else would ever assign them one.
    /// Returns `nil` when there was nothing to do, so callers can skip a pointless write.
    static func backfillMissingIDs(in text: NSAttributedString) -> NSAttributedString? {
        guard text.length > 0 else { return nil }
        let mutable = NSMutableAttributedString(attributedString: text)
        var changed = false

        for paragraph in mutable.paragraphRanges(intersecting: NSRange(location: 0, length: mutable.length)) {
            guard mutable.kind(at: paragraph.location) == .todo,
                  mutable.todoID(at: paragraph.location) == nil
            else { continue }
            mutable.addAttribute(.stickyTodoID, value: UUID().uuidString, range: paragraph)
            changed = true
        }
        return changed ? mutable : nil
    }
}
