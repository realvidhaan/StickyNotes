import Foundation

/// How urgent a checklist item is. Typed as a standalone run of `!` anywhere on the line:
/// `!` low, `!!` medium, `!!!` high.
enum TodoPriority: Int, Comparable, CaseIterable, Sendable {
    case low = 1, medium = 2, high = 3

    static func < (lhs: TodoPriority, rhs: TodoPriority) -> Bool { lhs.rawValue < rhs.rawValue }

    init?(bangCount: Int) {
        switch bangCount {
        case 1: self = .low
        case 2: self = .medium
        case 3...: self = .high
        default: return nil
        }
    }

    /// Matches the option names seeded into the Notion database.
    var notionName: String {
        switch self {
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        }
    }
}

/// How long a checklist item will take. Typed as a standalone `/easy`, `/medium`, or
/// `/hard` anywhere on the line — the same shape as the `!` priority token, not a
/// paragraph-converting markdown shortcut.
enum TodoEffort: String, CaseIterable, Sendable {
    case easy, medium, hard

    init?(slashToken: String) {
        switch slashToken {
        case "/easy": self = .easy
        case "/medium": self = .medium
        case "/hard": self = .hard
        default: return nil
        }
    }

    /// Matches the option names in the Notion database's Effort level column.
    var notionName: String {
        switch self {
        case .easy: "Easy"
        case .medium: "Medium"
        case .hard: "Hard"
        }
    }
}

/// One checklist line, split into the parts that carry meaning.
///
/// The tokens stay in the note as ordinary typed text — nothing here rewrites what was
/// typed. They are only *interpreted*: stripped from the title pushed to Notion, and given
/// a background chip by the editor so the line still reads cleanly.
struct TodoLine: Equatable {
    /// The line with every recognised token removed.
    var title: String
    /// `nil` means "inherit the note's own title".
    var category: String?
    var due: Date?
    var priority: TodoPriority?
    var effort: TodoEffort?
    /// Hour/minute of a `remind:` token, in 24-hour form. `due` carries the day it applies
    /// to — defaulted to today when `remind:` shows up with no `^date` of its own.
    var remindHour: Int?
    var remindMinute: Int?
    /// Whether `remindHour` came from a bare 1–12 with no `am`/`pm`, and so could equally
    /// mean the twelve hours later. `TodoParser` picks; see `TodoSyntax.hour24`.
    var remindHourIsAmbiguous = false

    /// Token ranges, relative to the string passed to `parse`. Used only for drawing.
    var categoryRange: NSRange?
    var dueRange: NSRange?
    var priorityRange: NSRange?
    var effortRange: NSRange?
    /// The literal `remind:` keyword, while it's still live text being typed. `nil` once
    /// the editor has collapsed it into `remindMarker` — that transition is what the editor
    /// watches for to know a line is done and ready to collapse.
    var remindLabelRange: NSRange?
    /// The typed time itself (`8:30`, `8:30pm`, `20:30`) — stays visible, chipped the same
    /// way a due date's own text does.
    var remindValueRange: NSRange?
    /// The one character that becomes the alarm mark: the standalone `^` or the space
    /// after a `^date` token while `remind:` is still live text, or `TodoSyntax.remindMarker`
    /// once it's collapsed. Always exactly one character, which is what keeps hiding it as
    /// simple as a due date's own caret.
    var remindTriggerRange: NSRange?

    /// Overdue is measured in whole days: something due today is never overdue, however
    /// late in the day it is.
    var isOverdue: Bool {
        guard let due else { return false }
        return due < Calendar.current.startOfDay(for: Date())
    }

    init(
        title: String, category: String? = nil, due: Date? = nil,
        priority: TodoPriority? = nil, effort: TodoEffort? = nil
    ) {
        self.title = title
        self.category = category
        self.due = due
        self.priority = priority
        self.effort = effort
    }
}

/// The inline mini-language for checklist lines.
///
/// Deliberately three tiny, unambiguous tokens rather than anything resembling a query
/// syntax — every one of them has to survive being typed by hand mid-sentence without
/// swallowing ordinary prose.
enum TodoSyntax {

    static func parse(_ raw: String) -> TodoLine {
        let ns = raw as NSString
        var line = TodoLine(title: raw)
        var consumed: [NSRange] = []

        if let category = categoryToken(in: ns) {
            line.category = category.name
            line.categoryRange = category.range
            consumed.append(category.range)
        }
        if let priority = priorityToken(in: ns) {
            line.priority = priority.value
            line.priorityRange = priority.range
            consumed.append(priority.range)
        }
        if let due = dueToken(in: ns) {
            line.due = due.date
            line.dueRange = due.range
            consumed.append(due.range)
        }
        if let effort = effortToken(in: ns) {
            line.effort = effort.value
            line.effortRange = effort.range
            consumed.append(effort.range)
        }
        if let remind = remindToken(in: ns, dueRange: line.dueRange) {
            line.remindHour = remind.hour
            line.remindMinute = remind.minute
            line.remindHourIsAmbiguous = remind.ambiguous
            line.remindLabelRange = remind.label
            line.remindValueRange = remind.value
            line.remindTriggerRange = remind.trigger
            consumed.append(remind.trigger)
            if let label = remind.label { consumed.append(label) }
            consumed.append(remind.value)
            // `remind:` with no `^date` of its own means "today" — Notion still needs a day
            // to hang the time on, and there is no more natural default than the one the
            // line was typed on.
            if line.due == nil {
                line.due = Calendar.current.startOfDay(for: Date())
            }
        }

        line.title = strip(consumed, from: ns)
        return line
    }

    // MARK: - Category

    /// `@category:` at the head of the line.
    ///
    /// A colon terminates it, which is what makes multi-word categories (`@long term:`)
    /// parse at all. A bare `@name` with no colon is deliberately left alone — that is far
    /// more likely to be a real mention than a category.
    private static func categoryToken(in ns: NSString) -> (range: NSRange, name: String)? {
        var start = 0
        while start < ns.length, isSpace(ns.character(at: start)) { start += 1 }
        guard start < ns.length, ns.character(at: start) == unichar(UInt8(ascii: "@")) else { return nil }

        let searchRange = NSRange(location: start, length: ns.length - start)
        let colon = ns.range(of: ":", range: searchRange)
        guard colon.location != NSNotFound else { return nil }

        let nameRange = NSRange(location: start + 1, length: colon.location - start - 1)
        let name = ns.substring(with: nameRange).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }

        let range = NSRange(location: start, length: colon.location + colon.length - start)
        return (range, name)
    }

    // MARK: - Priority

    private static let priorityExpression = try? NSRegularExpression(
        pattern: "(?:^|\\s)(!{1,3})(?=\\s|$)")

    private static func priorityToken(in ns: NSString) -> (range: NSRange, value: TodoPriority)? {
        guard let expression = priorityExpression else { return nil }
        let full = NSRange(location: 0, length: ns.length)
        guard let match = expression.firstMatch(in: ns as String, options: [], range: full)
        else { return nil }
        let bangs = match.range(at: 1)
        guard bangs.location != NSNotFound, let value = TodoPriority(bangCount: bangs.length)
        else { return nil }
        return (bangs, value)
    }

    // MARK: - Effort

    private static let effortExpression = try? NSRegularExpression(
        pattern: "(?:^|\\s)(/easy|/medium|/hard)(?=\\s|$)")

    private static func effortToken(in ns: NSString) -> (range: NSRange, value: TodoEffort)? {
        guard let expression = effortExpression else { return nil }
        let full = NSRange(location: 0, length: ns.length)
        guard let match = expression.firstMatch(in: ns as String, options: [], range: full)
        else { return nil }
        let token = match.range(at: 1)
        guard token.location != NSNotFound,
              let value = TodoEffort(slashToken: ns.substring(with: token))
        else { return nil }
        return (token, value)
    }

    // MARK: - Due date

    private static let dateDetector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.date.rawValue)

    /// Short forms `NSDataDetector` doesn't recognise on its own.
    private static let aliases: [String: String] = [
        "mon": "monday", "tue": "tuesday", "tues": "tuesday", "wed": "wednesday",
        "thu": "thursday", "thur": "thursday", "thurs": "thursday", "fri": "friday",
        "sat": "saturday", "sun": "sunday",
        "tmr": "tomorrow", "tom": "tomorrow", "tdy": "today",
    ]

    /// `^` immediately followed by a single unbroken word: `^fri`, `^tomorrow`, `^8/9`,
    /// `^next-friday`.
    ///
    /// One word, no spaces, on purpose. Allowing spaces would mean guessing where the date
    /// ends, and guessing wrong eats the rest of the user's sentence. A hyphen stands in
    /// for the space in the rare two-word case.
    private static func dueToken(in ns: NSString) -> (range: NSRange, date: Date)? {
        let caret = ns.range(of: "^")
        guard caret.location != NSNotFound else { return nil }

        var end = caret.location + 1
        while end < ns.length, !isSpace(ns.character(at: end)) { end += 1 }
        let wordLength = end - caret.location - 1
        guard wordLength > 0 else { return nil }

        let word = ns.substring(with: NSRange(location: caret.location + 1, length: wordLength))
        guard let date = date(from: word) else { return nil }
        return (NSRange(location: caret.location, length: end - caret.location), date)
    }

    /// Resolves a single token to a date, or gives up.
    ///
    /// Giving up is the important half: an unparseable `^something` must leave the text
    /// completely alone rather than silently swallowing it.
    static func date(from word: String) -> Date? {
        // Numeric forms go first: `NSDataDetector` refuses single-digit days and months
        // ("8/9" reads as a fraction to it) while happily parsing "12/25", so leaving it in
        // charge would make the syntax work only for half the year.
        if let numeric = numericDate(from: word) { return numeric }

        guard let detector = dateDetector else { return nil }
        // Only expand separators for word-ish tokens — "2026-08-09" must keep its hyphens.
        let hasDigits = word.contains(where: \.isNumber)
        let spaced = hasDigits
            ? word
            : word.replacingOccurrences(of: "-", with: " ")
                  .replacingOccurrences(of: "_", with: " ")
        let expanded = aliases[spaced.lowercased()] ?? spaced

        let range = NSRange(location: 0, length: (expanded as NSString).length)
        guard let match = detector.firstMatch(in: expanded, options: [], range: range),
              match.range.location == 0,
              let date = match.date
        else { return nil }
        return date
    }

    private static let numericExpression = try? NSRegularExpression(
        pattern: "^(\\d{1,2})[/-](\\d{1,2})(?:[/-](\\d{2,4}))?$")

    /// `8/9`, `8-9`, `12/25/26`.
    private static func numericDate(from token: String) -> Date? {
        guard let expression = numericExpression else { return nil }
        let ns = token as NSString
        guard let match = expression.firstMatch(
                in: token, options: [], range: NSRange(location: 0, length: ns.length)),
              let month = Int(ns.substring(with: match.range(at: 1))),
              let day = Int(ns.substring(with: match.range(at: 2))),
              (1...12).contains(month), (1...31).contains(day)
        else { return nil }

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        var components = DateComponents()
        components.month = month
        components.day = day

        if match.range(at: 3).location != NSNotFound {
            let raw = Int(ns.substring(with: match.range(at: 3))) ?? 0
            components.year = raw < 100 ? 2_000 + raw : raw
            return calendar.date(from: components)
        }

        components.year = calendar.component(.year, from: today)
        guard let candidate = calendar.date(from: components) else { return nil }
        // A bare `M/D` means the nearest one. Roll forward a year only when it would
        // otherwise land far in the past, so "8/1" typed on the 2nd still reads as
        // yesterday rather than jumping eleven months into the future.
        if let months = calendar.dateComponents([.month], from: candidate, to: today).month,
           months > 6 {
            components.year = (components.year ?? 0) + 1
            return calendar.date(from: components)
        }
        return candidate
    }

    // MARK: - Reminder

    /// Written in place of a spelled-out `remind:` the moment you move on from the line
    /// that typed it — one character, so it can be hidden the exact way a due date's own
    /// caret already is, with nothing left over to leave a gap. `U+FFFC` is Unicode's own
    /// stand-in for "something non-textual is here", which is exactly the job it's doing.
    static let remindMarker = "\u{FFFC}"

    private static let remindExpression = try? NSRegularExpression(
        pattern: "(remind:)\\s*(\\d{1,2})(?::([0-5]\\d))?\\s*([ap]m)?",
        options: [.caseInsensitive])

    private static let collapsedRemindExpression = try? NSRegularExpression(
        pattern: NSRegularExpression.escapedPattern(for: remindMarker)
            + "\\s*(\\d{1,2})(?::([0-5]\\d))?\\s*([ap]m)?")

    /// `remind: <time>`, anchored immediately after `^` when the line has no date of its
    /// own, or immediately after a `^<date>` token with exactly one separating space —
    /// or, once the editor has collapsed it, `remindMarker` directly followed by the time.
    ///
    /// One trigger character either way — the standalone `^`, the space after a due date,
    /// or the marker itself — which is what the editor hides to make room for the alarm
    /// mark. Requiring the live form to sit right after one of those, rather than searching
    /// the whole line for the word "remind", is what keeps an ordinary sentence containing
    /// "remind" from being mistaken for the token.
    private static func remindToken(
        in ns: NSString, dueRange: NSRange?
    ) -> (trigger: NSRange, label: NSRange?, value: NSRange, hour: Int, minute: Int, ambiguous: Bool)? {
        if let collapsed = collapsedRemindToken(in: ns) { return collapsed }

        guard let expression = remindExpression else { return nil }

        let trigger: NSRange
        if let dueRange {
            let spaceLocation = NSMaxRange(dueRange)
            guard spaceLocation < ns.length, isSpace(ns.character(at: spaceLocation)) else { return nil }
            trigger = NSRange(location: spaceLocation, length: 1)
        } else {
            let caret = ns.range(of: "^")
            guard caret.location != NSNotFound else { return nil }
            trigger = caret
        }

        let start = NSMaxRange(trigger)
        guard start <= ns.length else { return nil }
        let searchRange = NSRange(location: start, length: ns.length - start)
        guard let match = expression.firstMatch(
            in: ns as String, options: [.anchored], range: searchRange)
        else { return nil }

        let label = match.range(at: 1)
        let hourRange = match.range(at: 2)
        guard label.location != NSNotFound, hourRange.location != NSNotFound,
              let rawHour = Int(ns.substring(with: hourRange))
        else { return nil }

        let minute = match.range(at: 3).location != NSNotFound
            ? Int(ns.substring(with: match.range(at: 3))) ?? 0 : 0
        let meridiem = match.range(at: 4).location != NSNotFound
            ? ns.substring(with: match.range(at: 4)).lowercased() : nil
        guard let time = hour24(rawHour, meridiem: meridiem) else { return nil }

        // Starts at the hour digit itself, not at the end of the label — any whitespace
        // typed between the colon and the time is neither hidden nor shown as part of the
        // value, it just falls out of both ranges and reads as ordinary word-spacing.
        let value = NSRange(location: hourRange.location, length: NSMaxRange(match.range) - hourRange.location)
        return (trigger, label, value, time.hour, minute, time.ambiguous)
    }

    /// The already-collapsed form: `remindMarker` immediately followed by the time, with
    /// no label left to hide because there's no longer a word to hide. `label` comes back
    /// `nil` — that's the signal the editor uses to know this line is already done.
    private static func collapsedRemindToken(
        in ns: NSString
    ) -> (trigger: NSRange, label: NSRange?, value: NSRange, hour: Int, minute: Int, ambiguous: Bool)? {
        guard let expression = collapsedRemindExpression else { return nil }
        let marker = ns.range(of: remindMarker)
        guard marker.location != NSNotFound else { return nil }

        let searchRange = NSRange(location: marker.location, length: ns.length - marker.location)
        guard let match = expression.firstMatch(
            in: ns as String, options: [.anchored], range: searchRange)
        else { return nil }

        let hourRange = match.range(at: 1)
        guard hourRange.location != NSNotFound, let rawHour = Int(ns.substring(with: hourRange))
        else { return nil }
        let minute = match.range(at: 2).location != NSNotFound
            ? Int(ns.substring(with: match.range(at: 2))) ?? 0 : 0
        let meridiem = match.range(at: 3).location != NSNotFound
            ? ns.substring(with: match.range(at: 3)).lowercased() : nil
        guard let time = hour24(rawHour, meridiem: meridiem) else { return nil }

        let value = NSRange(location: hourRange.location, length: NSMaxRange(match.range) - hourRange.location)
        return (marker, nil, value, time.hour, minute, time.ambiguous)
    }

    /// How a reminder time is spelled back into the line once the editor has settled which
    /// of the two readings of a bare hour was meant. Always explicit about `am`/`pm`, so
    /// re-parsing it later can never reach a different answer than the one shown.
    ///
    /// Built by hand rather than with `DateFormatter`: this string has to survive being fed
    /// back through `remindExpression`, and a locale using non-ASCII digits — or a 24-hour
    /// clock, or a narrow no-break space before the meridiem — would produce something that
    /// no longer matches the pattern that wrote it.
    static func normalizedTime(hour: Int, minute: Int) -> String {
        let meridiem = hour < 12 ? "am" : "pm"
        let twelve = hour % 12 == 0 ? 12 : hour % 12
        return String(format: "%d:%02d%@", twelve, minute, meridiem)
    }

    /// An explicit `am`/`pm` is always taken literally. A bare hour of 13 or more can only
    /// be 24-hour, so it is unambiguous too.
    ///
    /// A bare hour of 1–12 is genuinely ambiguous, and reporting that is the whole point of
    /// the second return value. Reading it as AM — which is what this used to do — meant
    /// `remind: 8` typed at nine in the evening resolved to eight o'clock *that morning*,
    /// thirteen hours in the past, and a past reminder is silently dropped. The single most
    /// common way to type a reminder was therefore also a guaranteed way to get nothing at
    /// all. `TodoParser` resolves the ambiguity against the clock instead; this only reports
    /// it, because `TodoSyntax` is pure and has no business reading the time.
    private static func hour24(_ raw: Int, meridiem: String?) -> (hour: Int, ambiguous: Bool)? {
        if let meridiem {
            guard (1...12).contains(raw) else { return nil }
            if raw == 12 { return (meridiem == "am" ? 0 : 12, false) }
            return (meridiem == "pm" ? raw + 12 : raw, false)
        }
        guard (0...23).contains(raw) else { return nil }
        return (raw, (1...12).contains(raw))
    }

    // MARK: - Helpers

    /// Removes the token ranges by *keeping* everything they don't cover.
    ///
    /// Deleting them one at a time looks simpler and is wrong: the tokens can overlap. A
    /// category runs to its colon, so `@a^fri x: y` has the date sitting inside the
    /// category, and deleting the inner one first leaves the outer range pointing past the
    /// end of a now-shorter string — an out-of-bounds crash on a line someone could
    /// plausibly type. Working with a set of kept indices has no such ordering to get wrong.
    private static func strip(_ ranges: [NSRange], from ns: NSString) -> String {
        var kept = IndexSet(integersIn: 0..<ns.length)
        for range in ranges where range.length > 0 {
            guard range.location >= 0, NSMaxRange(range) <= ns.length else { continue }
            kept.subtract(IndexSet(integersIn: range.location..<NSMaxRange(range)))
        }

        var result = ""
        for run in kept.rangeView {
            result += ns.substring(with: NSRange(location: run.lowerBound, length: run.count))
        }
        return result
            .replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isSpace(_ character: unichar) -> Bool {
        guard let scalar = UnicodeScalar(character) else { return false }
        return CharacterSet.whitespaces.contains(scalar)
    }
}
