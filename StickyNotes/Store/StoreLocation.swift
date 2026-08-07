import Foundation

/// The single place that knows where anything lives on disk.
///
/// Deliberately isolated: if a read-only WidgetKit companion is ever added, it will need a
/// shared App Group container instead of Application Support, and that becomes a change to
/// `root` alone rather than a change scattered through the app.
enum StoreLocation {
    static let bundleFolder = "StickyNotes"

    static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appending(path: bundleFolder, directoryHint: .isDirectory)
    }

    static var notesDirectory: URL { root.appending(path: "notes", directoryHint: .isDirectory) }
    static var trashDirectory: URL { root.appending(path: "trash", directoryHint: .isDirectory) }

    /// Which checklist items have been pushed to Notion, and where they landed. One file
    /// for the whole app rather than one per note — it describes the sync, not the notes.
    static var notionSyncStateURL: URL {
        root.appending(path: "notion-sync-state.json", directoryHint: .notDirectory)
    }

    /// Reminders deliberately have no state file. An earlier version kept one here and it
    /// is exactly what broke them: entries were written when a reminder was scheduled but
    /// never removed once it fired, so every launch re-armed a growing pile of already-past
    /// reminders and fired them all instantly. The OS's own pending-request list is the only
    /// record now — see `ReminderScheduler`. This removes whatever that version left behind.
    static func removeLegacyReminderState() {
        try? FileManager.default.removeItem(
            at: root.appending(path: "reminder-state.json", directoryHint: .notDirectory))
    }

    /// Metadata (position, colours, timestamps).
    static func metadataURL(_ id: UUID, inTrash: Bool = false) -> URL {
        (inTrash ? trashDirectory : notesDirectory)
            .appending(path: "\(id.uuidString).json", directoryHint: .notDirectory)
    }

    /// The note's rich text, as an archived `NSAttributedString`.
    ///
    /// Archived rather than RTF because RTF silently drops the custom paragraph attributes
    /// that carry checkbox state. RTF is the *export* format, not the storage format.
    static func textURL(_ id: UUID, inTrash: Bool = false) -> URL {
        (inTrash ? trashDirectory : notesDirectory)
            .appending(path: "\(id.uuidString).sticky", directoryHint: .notDirectory)
    }

    static func ensureDirectories() throws {
        for dir in [notesDirectory, trashDirectory] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
