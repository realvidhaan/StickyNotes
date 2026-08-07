import AppKit
import Observation
import os

/// Owns every note's metadata and text on disk.
///
/// Main-actor and synchronous on purpose. These are a handful of sub-10KB files on an SSD;
/// an actor would buy nothing measurable and would make every read `await`, which in SwiftUI
/// means views render empty and fill in later — notes visibly flashing on open.
@MainActor
@Observable
final class NoteStore {
    private(set) var notes: [UUID: Note] = [:]

    private let log = Logger(subsystem: "com.vidhaan.stickynotes", category: "store")
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// Pending debounced saves, keyed by note. Cancelled and rescheduled on each edit.
    private var pendingSaves: [UUID: Task<Void, Never>] = [:]
    private static let autosaveDelay: Duration = .milliseconds(400)

    /// Notified after every content change. Weak and optional so the store keeps working —
    /// and keeps being testable — with nothing attached.
    weak var syncHook: (any NoteSyncHook)?

    /// The checklist item each note's caret is currently sitting in, if any. Sync consults
    /// this to hold that one item back rather than pushing whatever partial text is on the
    /// line the moment a debounce fires — see `setActiveTodo(_:for:)`.
    private var activeTodo: [UUID: String] = [:]

    // MARK: - Loading

    func loadAll() {
        do {
            try StoreLocation.ensureDirectories()
        } catch {
            log.error("could not create store directories: \(error.localizedDescription)")
            return
        }

        let urls = (try? FileManager.default.contentsOfDirectory(
            at: StoreLocation.notesDirectory,
            includingPropertiesForKeys: nil)) ?? []

        for url in urls where url.pathExtension == "json" {
            do {
                var note = try decoder.decode(Note.self, from: Data(contentsOf: url))
                // Backfill the menu-bar label for notes written before titles existed, or
                // never edited since. Only pays the unarchiving cost when it's missing.
                if note.title.isEmpty, let text = text(for: note.id) {
                    note.title = Self.title(from: text.string)
                    if !note.title.isEmpty { saveMetadataNow(note) }
                }
                notes[note.id] = note
                backfillTodoIDs(note.id)
            } catch {
                // One corrupt note must never stop the others from loading.
                log.error("skipping unreadable note at \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        log.info("loaded \(self.notes.count) notes")
    }

    /// Every class that can legitimately appear inside a note's attributed string.
    ///
    /// Secure coding requires these to be declared up front. Decoding with only
    /// `NSAttributedString` allowed happens to work today, but any attribute value whose
    /// class isn't listed makes the *whole* decode throw — which would mean silently losing
    /// a note's contents. Being explicit is the difference between a rendering bug and data loss.
    static let allowedTextClasses: [AnyClass] = [
        NSAttributedString.self, NSMutableAttributedString.self,
        NSParagraphStyle.self, NSMutableParagraphStyle.self,
        NSFont.self, NSColor.self, NSTextTab.self, NSTextAttachment.self,
        NSNumber.self, NSString.self, NSURL.self, NSDictionary.self, NSArray.self,
    ]

    func text(for id: UUID) -> NSAttributedString? {
        guard let data = try? Data(contentsOf: StoreLocation.textURL(id)) else { return nil }
        do {
            return try NSKeyedUnarchiver.unarchivedObject(
                ofClasses: Self.allowedTextClasses, from: data) as? NSAttributedString
        } catch {
            log.error("unreadable text for \(id.uuidString): \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Mutating

    @discardableResult
    func create(at origin: CGPoint, appearance: NoteAppearance = .pink) -> Note {
        let note = Note(
            frame: CGRect(origin: origin, size: Note.defaultSize),
            displayUUID: Screens.uuid(containing: origin),
            appearance: appearance
        )
        notes[note.id] = note
        saveMetadataNow(note)
        return note
    }

    func update(_ note: Note) {
        var updated = note
        updated.modifiedAt = Date()
        notes[note.id] = updated
        scheduleSave(updated.id)
    }

    /// Soft-delete: metadata and text move to `trash/` so the note can be restored.
    /// A hard delete here would be unrecoverable — the note's undo manager dies with its window.
    func moveToTrash(_ id: UUID) {
        guard notes[id] != nil else { return }
        // Before the files move, so the hook still sees a coherent world.
        syncHook?.noteWasTrashed(id)
        pendingSaves[id]?.cancel()
        pendingSaves[id] = nil
        activeTodo[id] = nil
        let fm = FileManager.default
        for (live, trashed) in [
            (StoreLocation.metadataURL(id), StoreLocation.metadataURL(id, inTrash: true)),
            (StoreLocation.textURL(id), StoreLocation.textURL(id, inTrash: true)),
        ] {
            try? fm.removeItem(at: trashed)
            try? fm.moveItem(at: live, to: trashed)
        }
        notes[id] = nil
    }

    func restoreFromTrash(_ id: UUID) {
        let fm = FileManager.default
        for (live, trashed) in [
            (StoreLocation.metadataURL(id), StoreLocation.metadataURL(id, inTrash: true)),
            (StoreLocation.textURL(id), StoreLocation.textURL(id, inTrash: true)),
        ] {
            try? fm.moveItem(at: trashed, to: live)
        }
        if let data = try? Data(contentsOf: StoreLocation.metadataURL(id)),
           let note = try? decoder.decode(Note.self, from: data) {
            notes[note.id] = note
        }
    }

    // MARK: - Saving

    func scheduleSave(_ id: UUID) {
        pendingSaves[id]?.cancel()
        pendingSaves[id] = Task { [weak self] in
            try? await Task.sleep(for: NoteStore.autosaveDelay)
            guard !Task.isCancelled, let self else { return }
            self.flush(id)
        }
    }

    func setText(_ text: NSAttributedString, for id: UUID) {
        pendingText[id] = text
        if var note = notes[id] {
            note.modifiedAt = Date()
            note.title = Self.title(from: text.string)
            notes[id] = note
        }
        scheduleSave(id)
        syncHook?.noteTextDidChange(id)
    }

    /// The newest text for a note, whether or not it has reached disk yet.
    ///
    /// `text(for:)` reads the file; anything edited in the last few hundred milliseconds is
    /// still sitting in `pendingText`. Sync has to see the newer of the two or it pushes
    /// stale content.
    func currentText(for id: UUID) -> NSAttributedString? {
        pendingText[id] ?? text(for: id)
    }

    /// Called as the caret moves between checklist items (or off them entirely).
    ///
    /// A change here means the *previous* active item, if any, just became eligible to
    /// sync — the user has moved on from it. Re-poking the hook is what turns "left the
    /// line" into an actual push, rather than leaving that item stranded until some
    /// unrelated future edit happens to fire the debounce again.
    func setActiveTodo(_ id: String?, for noteID: UUID) {
        guard activeTodo[noteID] != id else { return }
        activeTodo[noteID] = id
        syncHook?.noteTextDidChange(noteID)
    }

    func activeTodo(for noteID: UUID) -> String? {
        activeTodo[noteID]
    }

    /// Gives an id to checklist items written before Notion sync existed.
    ///
    /// Runs once per note at load. Ticking a box doesn't route through `setKind`, so
    /// without this pass those items would never get one and would never sync.
    private func backfillTodoIDs(_ id: UUID) {
        guard let text = text(for: id),
              let updated = TodoParser.backfillMissingIDs(in: text)
        else { return }
        pendingText[id] = updated
        flush(id)
        log.info("backfilled todo ids for \(id.uuidString, privacy: .public)")
    }

    /// First non-empty line, for the menu-bar list.
    static func title(from string: String) -> String {
        let line = string
            .split(separator: "\n", omittingEmptySubsequences: true)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let line else { return "" }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 40 ? String(trimmed.prefix(40)) + "…" : trimmed
    }

    /// Deletes trashed notes older than 30 days. Called once at launch — the trash is a
    /// safety net, not an archive.
    func sweepTrash(olderThan days: Int = 30) {
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(
            at: StoreLocation.trashDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for url in urls {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            if let modified, modified < cutoff {
                try? fm.removeItem(at: url)
                log.info("swept \(url.lastPathComponent, privacy: .public) from trash")
            }
        }
    }

    /// Notes in the trash, newest first. Read straight from disk — the trash isn't held in
    /// memory because it's only ever looked at when the user opens the menu.
    func trashedNotes() -> [Note] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: StoreLocation.trashDirectory,
            includingPropertiesForKeys: nil)) ?? []
        return urls
            .filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(Note.self, from: Data(contentsOf: $0)) }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    private var pendingText: [UUID: NSAttributedString] = [:]

    /// Write a single note immediately, cancelling any debounce for it.
    func flush(_ id: UUID) {
        pendingSaves[id]?.cancel()
        pendingSaves[id] = nil
        guard let note = notes[id] else { return }
        saveMetadataNow(note)
        if let text = pendingText.removeValue(forKey: id) {
            do {
                let data = try NSKeyedArchiver.archivedData(withRootObject: text, requiringSecureCoding: true)
                try AtomicFile.write(data, to: StoreLocation.textURL(id))
            } catch {
                log.error("failed to write text for \(id.uuidString): \(error.localizedDescription)")
            }
        }
    }

    /// Called on quit and on sleep — anything still debounced must hit disk.
    func flushAll() {
        for id in Set(pendingSaves.keys).union(pendingText.keys) { flush(id) }
    }

    private func saveMetadataNow(_ note: Note) {
        do {
            try StoreLocation.ensureDirectories()
            try AtomicFile.write(try encoder.encode(note), to: StoreLocation.metadataURL(note.id))
        } catch {
            log.error("failed to write metadata for \(note.id.uuidString): \(error.localizedDescription)")
        }
    }
}

enum AtomicFile {
    /// Temp-file + rename within the same directory, so a crash mid-write can never
    /// leave a half-written note behind.
    static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic])
    }
}
