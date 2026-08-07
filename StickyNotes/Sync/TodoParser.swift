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
    /// When a `remind:` token is on the line: `due`'s day combined with the time that was
    /// typed. Nothing here talks to Notion's own reminder system directly — the public API
    /// has no way to set one — this is what turns into the native macOS notification
    /// (`ReminderScheduler`) and, on the Notion side, a timestamp on the Due property
    /// instead of a bare day, so a reminder toggled on for that column in Notion itself
    /// fires at the right time too.
    let remindAt: Date?
    /// Whether the reminder should come back every day at that time until the box is ticked,
    /// which is what a `remind:` with no `^date` of its own means: a time but no day is a
    /// standing "at 8" rather than a one-off on whichever day it happened to be typed. A
    /// dated reminder (`^fri remind: 8pm`) fires once and is done.
    ///
    /// `ReminderScheduler` turns this straight into `UNCalendarNotificationTrigger`'s
    /// `repeats`, so the OS does the recurring for us and `remindAt` is only ever the *next*
    /// occurrence.
    let remindRepeatsDaily: Bool
    /// The note this was typed in. Kept separate from `category` so re-tagging an item
    /// (`@long term:`) never loses track of where it actually lives.
    let sourceNote: String
    let noteID: UUID

    /// Day-granular form of `due`, which is both what Notion is sent and what the sync
    /// state remembers — comparing formatted days keeps a time-of-day difference from
    /// looking like a change worth pushing.
    var dueDay: String? { due.map(ParsedTodo.dayFormatter.string(from:)) }

    /// What Notion's Due property should actually hold: a bare day normally, or — once a
    /// `remind:` time is attached — a full timestamp, so a reminder enabled on that column
    /// in Notion's own UI fires at the time that was typed rather than at midnight.
    var notionDueValue: String? { remindAt.map(ParsedTodo.timestampFormatter.string(from:)) ?? dueDay }

    static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let timestampFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = .current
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
                remindAt: Self.remindAt(
                    due: line.due,
                    hour: line.remindHour,
                    minute: line.remindMinute,
                    ambiguousHour: line.remindHourIsAmbiguous,
                    // `parse` fills `due` in for a bare `remind:` but leaves `dueRange` nil,
                    // so this is exactly "the user typed a day" versus "we assumed one".
                    explicitDay: line.dueRange != nil),
                remindRepeatsDaily: line.remindHour != nil && line.dueRange == nil,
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

    /// Combines the due day with the reminder's own hour/minute — never the day's time
    /// component, which `^<date>` never promises to have set meaningfully in the first place.
    ///
    /// The only place in this parser that reads the clock, and it has to: a time with no day
    /// attached only means anything relative to now. Two rules, both aimed at the same
    /// failure — a reminder that resolves into the past is silently never delivered, which
    /// is indistinguishable from the feature being broken.
    ///
    /// 1. An ambiguous bare hour (`remind: 8`, no `am`/`pm`) may mean either `8` or `20`.
    ///    Whichever comes sooner without already having passed wins.
    /// 2. A day nobody typed rolls forward rather than resolving into this morning. An
    ///    explicitly typed `^date` is always taken literally, even when that means the
    ///    reminder is past and gets dropped — the user said which day they meant.
    static func remindAt(
        due: Date?, hour: Int?, minute: Int?,
        ambiguousHour: Bool, explicitDay: Bool, now: Date = Date()
    ) -> Date? {
        guard let due, let hour, let minute else { return nil }
        let calendar = Calendar.current

        func instant(day: Date, hour: Int, dayOffset: Int) -> Date? {
            var components = calendar.dateComponents([.year, .month, .day], from: day)
            components.hour = hour
            components.minute = minute
            guard let base = calendar.date(from: components) else { return nil }
            return dayOffset == 0 ? base : calendar.date(byAdding: .day, value: dayOffset, to: base)
        }

        let hours = ambiguousHour ? [hour, (hour + 12) % 24] : [hour]
        // Tomorrow only exists as a fallback for a day we inferred; never for one that was
        // typed out, where moving the reminder to a different date would be a lie.
        let dayOffsets = explicitDay ? [0] : [0, 1]

        let candidates = dayOffsets
            .flatMap { offset in hours.compactMap { instant(day: due, hour: $0, dayOffset: offset) } }
            .sorted()
        return candidates.first(where: { $0 > now }) ?? candidates.first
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
