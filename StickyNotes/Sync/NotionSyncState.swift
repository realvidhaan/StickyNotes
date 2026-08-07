import Foundation
import os

/// What has already been pushed to Notion, and where it landed.
///
/// This file is the whole reason an edit updates a row instead of creating a new one, and
/// the reason a quiet edit (moving the caret, changing paper colour) costs zero API calls:
/// the coordinator diffs against this before it touches the network.
struct NotionSyncState: Codable {

    struct Entry: Codable, Equatable {
        var noteID: UUID
        var pageID: String
        var title: String
        var checked: Bool
        var category: String
        var dueDay: String?
        var remindAt: Date?
        var priority: Int?
        var effort: String?
        var pushedAt: Date

        /// True when nothing Notion cares about has changed since the last push.
        func matches(_ todo: ParsedTodo) -> Bool {
            title == todo.title
                && checked == todo.checked
                && category == todo.category
                && dueDay == todo.dueDay
                && remindAt == todo.remindAt
                && priority == todo.priority?.rawValue
                && effort == todo.effort?.rawValue
        }

        init(pageID: String, todo: ParsedTodo, pushedAt: Date = Date()) {
            self.noteID = todo.noteID
            self.pageID = pageID
            self.title = todo.title
            self.checked = todo.checked
            self.category = todo.category
            self.dueDay = todo.dueDay
            self.remindAt = todo.remindAt
            self.priority = todo.priority?.rawValue
            self.effort = todo.effort?.rawValue
            self.pushedAt = pushedAt
        }
    }

    /// Keyed by `stickyTodoID`.
    var entries: [String: Entry] = [:]

    // MARK: - Persistence

    private static let log = Logger(subsystem: "com.vidhaan.stickynotes", category: "notion-sync")

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// A missing or unreadable file is not an error worth surfacing — it just means
    /// nothing has synced yet, and the next push rebuilds what it needs.
    static func load() -> NotionSyncState {
        guard let data = try? Data(contentsOf: StoreLocation.notionSyncStateURL) else {
            return NotionSyncState()
        }
        do {
            return try decoder.decode(NotionSyncState.self, from: data)
        } catch {
            log.error("unreadable sync state, starting fresh: \(error.localizedDescription)")
            return NotionSyncState()
        }
    }

    func save() {
        do {
            try StoreLocation.ensureDirectories()
            try AtomicFile.write(try Self.encoder.encode(self), to: StoreLocation.notionSyncStateURL)
        } catch {
            Self.log.error("failed to write sync state: \(error.localizedDescription)")
        }
    }
}
