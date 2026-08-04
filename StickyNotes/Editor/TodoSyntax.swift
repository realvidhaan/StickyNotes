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

    /// Token ranges, relative to the string passed to `parse`. Used only for drawing.
    var categoryRange: NSRange?
    var dueRange: NSRange?
    var priorityRange: NSRange?
    var effortRange: NSRange?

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
