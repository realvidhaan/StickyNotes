import Foundation
import Observation
import os

/// Pushes checklist items to Notion, and nothing else.
///
/// Works by diffing rather than by reacting to individual events. Every debounced pass
/// re-reads a note's todos and compares them with what was last pushed, which means one
/// mechanism covers every case there is: a new item, an edited one, a ticked one, one that
/// stopped being a checklist line, one deleted outright, and a whole note thrown away.
/// There is no event type to forget to handle.
@MainActor
@Observable
final class NotionSyncCoordinator: NoteSyncHook {

    private let store: NoteStore
    private var state: NotionSyncState
    private var pending: [UUID: Task<Void, Never>] = [:]
    /// Notes with a `push` currently between `await`s, and notes that changed while one was
    /// running. Cancelling the debounce task doesn't stop a push that already started, so
    /// without this two pushes for the same note interleave at their suspension points:
    /// one archives a row the other is still holding a stale entry for, then writes that
    /// entry back — leaving the state pointing at a page that no longer exists.
    private var inFlight: Set<UUID> = []
    private var rerun: Set<UUID> = []

    /// Surfaced in Settings so a silent failure has somewhere to be seen.
    private(set) var lastError: String?
    private(set) var lastSyncedAt: Date?
    private(set) var isBusy = false

    private let log = Logger(subsystem: "com.vidhaan.stickynotes", category: "notion-sync")

    /// Longer than the store's own 400ms autosave, so the text on disk is already the text
    /// we're about to read.
    private static let debounce: Duration = .milliseconds(700)

    init(store: NoteStore) {
        self.store = store
        self.state = NotionSyncState.load()
    }

    // MARK: - NoteSyncHook

    func noteTextDidChange(_ id: UUID) {
        guard NotionConfig.isActive else { return }
        pending[id]?.cancel()
        pending[id] = Task { [weak self] in
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled, let self else { return }
            await self.push(noteID: id)
        }
    }

    func noteWasTrashed(_ id: UUID) {
        pending[id]?.cancel()
        pending[id] = nil
        guard NotionConfig.isActive else { return }
        Task { [weak self] in await self?.archiveAll(forNote: id) }
    }

    // MARK: - Manual

    /// Used by Settings after setup, and by "Sync Now".
    func syncEverything() {
        guard NotionConfig.isActive else { return }
        Task { [weak self] in
            guard let self else { return }
            self.isBusy = true
            for id in Array(self.store.notes.keys) { await self.push(noteID: id) }
            self.isBusy = false
        }
    }

    /// Flushes anything still waiting on its debounce. Called on quit, alongside the
    /// store's own flush.
    func flushPending() {
        let ids = Array(pending.keys)
        for id in ids { pending[id]?.cancel(); pending[id] = nil }
        guard NotionConfig.isActive, !ids.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            for id in ids { await self.push(noteID: id) }
        }
    }

    // MARK: - The diff

    /// Serialises pushes per note. A push arriving while one is running doesn't run
    /// concurrently — it asks the in-flight one to go round again when it finishes, so the
    /// newest text still gets pushed exactly once.
    private func push(noteID: UUID) async {
        guard !inFlight.contains(noteID) else {
            rerun.insert(noteID)
            return
        }
        inFlight.insert(noteID)
        defer { inFlight.remove(noteID) }

        repeat {
            rerun.remove(noteID)
            await pushOnce(noteID: noteID)
        } while rerun.contains(noteID)
    }

    private func pushOnce(noteID: UUID) async {
        guard NotionConfig.isActive,
              let token = NotionConfig.token,
              let dataSourceID = NotionConfig.dataSourceID,
              let schema = NotionConfig.schema,
              let note = store.notes[noteID]
        else { return }

        // An excluded note should have nothing of its own left in Notion.
        guard !note.excludedFromNotionSync else {
            await archiveAll(forNote: noteID)
            return
        }
        guard let text = store.currentText(for: noteID) else { return }

        let todos = TodoParser.todos(in: text, note: note)
        let live = Set(todos.map(\.id))
        var touched = false

        // The item the caret is actually sitting in right now — held back from every branch
        // below so a mid-word pause never pushes half-typed text, and an in-progress edit
        // never archives the row it hasn't finished replacing yet. It syncs normally once
        // the user moves on to a different line (`NoteStore.setActiveTodo` re-arms this
        // debounce the moment that happens).
        let active = store.activeTodo(for: noteID)

        // Anything this note used to own that isn't there any more. Deletion and "stopped
        // being a checklist line" are indistinguishable here, which is exactly right —
        // both mean the same thing to Notion.
        for (id, entry) in state.entries where entry.noteID == noteID && !live.contains(id) && id != active {
            await archive(todoID: id, token: token)
            touched = true
        }
        for todo in todos where todo.id != active {
            if await sync(todo, token: token, dataSourceID: dataSourceID, schema: schema) {
                touched = true
            }
        }
        if touched { state.save() }
    }

    /// Returns whether it actually talked to Notion.
    @discardableResult
    private func sync(
        _ todo: ParsedTodo, token: String, dataSourceID: String, schema: NotionSchema
    ) async -> Bool {
        if let entry = state.entries[todo.id] {
            guard !entry.matches(todo) else { return false }
            do {
                try await NotionAPIClient.updatePage(
                    entry.pageID, todo: todo, schema: schema, token: token)
                state.entries[todo.id] = NotionSyncState.Entry(pageID: entry.pageID, todo: todo)
                succeeded()
            } catch let error as NotionError where error.meansPageIsGone {
                // The row was deleted or trashed in Notion — by the user, or by a sync that
                // went wrong. Forget it so the next pass recreates it, rather than retrying
                // a dead page forever and leaving the item permanently missing.
                state.entries[todo.id] = nil
                log.info("page for todo \(todo.id, privacy: .public) is gone; recreating")
                // Fall through to the create below, so the item comes back on this pass
                // rather than only after the next edit.
            } catch {
                failed(error)
                return true
            }
            if state.entries[todo.id] != nil { return true }
        }

        do {
            let pageID = try await NotionAPIClient.createPage(
                todo, dataSourceID: dataSourceID, schema: schema, token: token)
            state.entries[todo.id] = NotionSyncState.Entry(pageID: pageID, todo: todo)
            succeeded()
        } catch {
            failed(error)
        }
        return true
    }

    private func archive(todoID: String, token: String) async {
        guard let entry = state.entries[todoID] else { return }
        do {
            try await NotionAPIClient.archivePage(entry.pageID, token: token)
            state.entries[todoID] = nil
            succeeded()
        } catch let error as NotionError where error.meansPageIsGone {
            // Already deleted or already in the trash — the outcome we wanted. Drop the
            // mapping either way, or a later edit matches a stale entry and skips creating
            // the page it needs.
            state.entries[todoID] = nil
        } catch {
            failed(error)
        }
    }

    private func archiveAll(forNote noteID: UUID) async {
        guard let token = NotionConfig.token else { return }
        let ids = state.entries.filter { $0.value.noteID == noteID }.map(\.key)
        guard !ids.isEmpty else { return }
        for id in ids { await archive(todoID: id, token: token) }
        state.save()
    }

    // MARK: - Status

    private func succeeded() {
        lastSyncedAt = Date()
        lastError = nil
    }

    /// A failure never propagates and never blocks anything. Leaving the sync state
    /// untouched *is* the retry: the next edit to that note tries again from scratch.
    private func failed(_ error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        lastError = message
        log.error("sync failed: \(message, privacy: .public)")
    }
}
