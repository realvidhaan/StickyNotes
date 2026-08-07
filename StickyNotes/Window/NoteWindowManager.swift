import AppKit
import Observation
import os
import SwiftUI

private let windowLog = Logger(subsystem: "com.vidhaan.stickynotes", category: "window")

/// Owns one `NotePanel` per open note and keeps window geometry in sync with the store.
@MainActor
@Observable
final class NoteWindowManager {
    private let store: NoteStore
    private var controllers: [UUID: NoteWindowController] = [:]

    var openNoteIDs: [UUID] { Array(controllers.keys) }

    init(store: NoteStore) {
        self.store = store
    }

    func restoreAll() {
        for note in store.notes.values.sorted(by: { $0.createdAt < $1.createdAt })
        where !note.isHidden {
            open(note)
        }
    }

    /// `seed` is written to the store *before* the window opens.
    ///
    /// Writing it afterwards doesn't work: SwiftUI builds the editor lazily, so the text
    /// view often doesn't exist yet and the text lands nowhere.
    @discardableResult
    func newNote(seed: NSAttributedString? = nil) -> UUID {
        let origin = Screens.cascadeOrigin(existing: store.notes.count, size: Note.defaultSize)
        let note = store.create(at: origin)
        if let seed {
            store.setText(seed, for: note.id)
            store.flush(note.id)
        }
        open(note, focus: true)
        return note.id
    }

    /// Notes for the menu-bar list, newest edit first. Includes hidden notes — that list is
    /// the only way to get one back.
    func listedNotes() -> [Note] {
        store.notes.values.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// An open checklist item that has come due.
    struct DueItem: Identifiable {
        let id: String
        let title: String
        let noteID: UUID
        let due: Date
        let isOverdue: Bool
    }

    /// Everything due today or already late, across every note.
    ///
    /// Answered entirely from local text — no Notion round trip — because the parser that
    /// sync uses works just as well as a query engine, and the menu has to open instantly.
    func dueTodos() -> [DueItem] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        var items: [DueItem] = []

        for note in store.notes.values {
            guard let text = store.currentText(for: note.id) else { continue }
            for todo in TodoParser.todos(in: text, note: note) {
                guard !todo.checked, let due = todo.due else { continue }
                let day = calendar.startOfDay(for: due)
                guard day <= today else { continue }
                items.append(DueItem(
                    id: todo.id, title: todo.title, noteID: note.id,
                    due: due, isOverdue: day < today))
            }
        }
        return items.sorted { $0.due < $1.due }
    }

    func isOpen(_ id: UUID) -> Bool { controllers[id] != nil }

    /// Re-reads a note's text from the store into its open window.
    func reload(_ id: UUID) { controllers[id]?.reloadText() }

    /// Brings a note back whether it was hidden or merely closed.
    func reveal(_ id: UUID) {
        guard var note = store.notes[id] else { return }
        if note.isHidden {
            note.isHidden = false
            store.update(note)
        }
        open(note, focus: true)
    }

    func trashedNotes() -> [Note] { store.trashedNotes() }

    func restoreFromTrash(_ id: UUID) {
        store.restoreFromTrash(id)
        guard let note = store.notes[id] else { return }
        open(note, focus: true)
    }

    func open(_ note: Note, focus: Bool = false) {
        if let existing = controllers[note.id] {
            existing.panel.orderFrontRegardless()
            if focus { existing.focusEditor() }
            return
        }
        let controller = NoteWindowController(note: note, store: store) { [weak self] id in
            self?.controllers[id] = nil
        }
        controllers[note.id] = controller
        controller.panel.orderFrontRegardless()
        windowLog.info("""
            opened note \(note.id.uuidString, privacy: .public) \
            frame=\(NSStringFromRect(controller.panel.frame), privacy: .public) \
            visible=\(controller.panel.isVisible, privacy: .public)
            """)
        if focus {
            NSApp.activate()
            controller.panel.makeKeyAndOrderFront(nil)
            controller.focusEditor()
        }
    }

    func close(_ id: UUID) {
        controllers[id]?.closeAndTrash()
    }

    func showAll() {
        NSApp.activate()
        for controller in controllers.values { controller.panel.orderFrontRegardless() }
    }

    func hideAll() {
        for controller in controllers.values { controller.panel.orderOut(nil) }
    }

    func focus(_ id: UUID) {
        guard let controller = controllers[id] else { return }
        NSApp.activate()
        controller.panel.makeKeyAndOrderFront(nil)
        controller.focusEditor()
    }

    /// Re-clamp every note onto a display that still exists. Without this, undocking a
    /// laptop parks notes at coordinates that no longer correspond to any screen.
    func reclampAll() {
        for controller in controllers.values { controller.reclamp() }
    }
}

/// One note's window, its content, and its persistence side effects.
@MainActor
final class NoteWindowController: NSObject, NSWindowDelegate {
    let panel: NotePanel
    private var note: Note
    private let store: NoteStore
    private let onClose: (UUID) -> Void
    private weak var textView: StickyTextView?
    private var geometrySaveTask: Task<Void, Never>?
    private var hosting: NSHostingView<AnyView>?
    private var backdrop: PaperBackdropView?
    private var cachedText: NSAttributedString?

    private static let pad = NoteView.shadowPadding

    init(note: Note, store: NoteStore, onClose: @escaping (UUID) -> Void) {
        self.note = note
        self.store = store
        self.onClose = onClose

        let clamped = Screens.clampToVisible(note.frame, preferring: note.displayUUID)
        // The stored frame is the *paper*; the window is larger so the shadow isn't clipped.
        panel = NotePanel(frame: clamped.insetBy(dx: -Self.pad, dy: -Self.pad))
        super.init()

        panel.delegate = self
        panel.apply(level: note.isFloating)
        panel.apply(allSpaces: note.showsOnAllSpaces)

        cachedText = store.text(for: note.id)

        // The paper silhouette, in window coordinates: inset by the transparent margin that
        // keeps the glow and shadow from being clipped at the window edge.
        let silhouette: (CGSize) -> Path = { size in
            let paper = CGRect(origin: .zero, size: size)
                .insetBy(dx: NoteView.shadowPadding, dy: NoteView.shadowPadding)
            return NoteView.curl.bodyPath(in: paper)
        }

        let container = NoteContentView()
        container.autoresizingMask = [.width, .height]
        // Clicks land only on the paper: not in the transparent margin, and not in the bite
        // taken out of the peeled corner.
        container.interactiveShape = silhouette

        let backdrop = PaperBackdropView()
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.material = .hudWindow
        backdrop.isEmphasized = false
        backdrop.autoresizingMask = [.width, .height]
        backdrop.pathProvider = silhouette

        let hosting = NSHostingView(rootView: AnyView(EmptyView()))
        hosting.autoresizingMask = [.width, .height]

        container.addSubview(backdrop)
        container.addSubview(hosting)
        panel.contentView = container

        self.backdrop = backdrop
        self.hosting = hosting
        applyBackdropAppearance()
        hosting.rootView = AnyView(makeContent())

        if clamped != note.frame {
            self.note.frame = clamped
            store.update(self.note)
        }
    }

    /// Applies a change on top of the *store's* copy, not this controller's.
    ///
    /// `note` here is a value captured when the window opened. The store meanwhile updates
    /// its own copy on every keystroke — title and `modifiedAt` — and writing this stale
    /// one back reverted whatever it had learned since. Moving a window after typing was
    /// enough to wipe the note's title, which is both its label in the menu bar and the
    /// "Source Note" its to-dos sync under.
    /// A note missing from the store has been trashed, and `update` would put it straight
    /// back — a debounced geometry save landing just after a delete was enough to
    /// resurrect it, file and all.
    private func updateNote(_ change: (inout Note) -> Void) {
        guard var current = store.notes[note.id] else { return }
        change(&current)
        note = current
        store.update(current)
    }

    private func makeContent() -> some View {
        NoteView(
            note: note,
            initialText: cachedText,
            onTextChange: { [weak self] text in
                guard let self else { return }
                self.store.setText(text, for: self.note.id)
            },
            onAppearanceChange: { [weak self] appearance in
                self?.setAppearance(appearance)
            },
            onSizeChange: { [weak self] size in
                self?.setPaperSize(size)
            },
            onFloatingChange: { [weak self] on in self?.setFloating(on) },
            onAllSpacesChange: { [weak self] on in self?.setAllSpaces(on) },
            onExcludedFromSyncChange: { [weak self] on in self?.setExcludedFromSync(on) },
            onHide: { [weak self] in self?.hide() },
            onDelete: { [weak self] in self?.closeAndTrash() },
            onTextViewReady: { [weak self] view in
                self?.textView = view
                view.onActiveTodoChange = { [weak self] id in
                    guard let self else { return }
                    self.store.setActiveTodo(id, for: self.note.id)
                }
            }
        )
    }

    /// Rebuilds the SwiftUI tree after the note record changes.
    ///
    /// SwiftUI diffs by position, so the editor gets `updateNSView` rather than being torn
    /// down — the caret and undo stack survive a colour change.
    private func refreshContent() {
        hosting?.rootView = AnyView(makeContent())
    }

    /// Keeps the blur's vibrancy on the same side as the paper: a light note must not sit
    /// on a dark-mode backdrop when the system is in dark mode, or the tint goes muddy.
    private func applyBackdropAppearance() {
        backdrop?.appearance = NSAppearance(named: note.appearance.isDark ? .darkAqua : .aqua)
    }

    private func setAppearance(_ appearance: NoteAppearance) {
        updateNote { $0.appearance = appearance }
        applyBackdropAppearance()
        refreshContent()
        // The editor recolours inherited ink itself; markers follow the new paper.
        textView?.paper = appearance
        textView?.reapplyInk()
    }

    private func setFloating(_ on: Bool) {
        updateNote { $0.isFloating = on }
        panel.apply(level: on)
        panel.orderFrontRegardless()
        refreshContent()
    }

    private func setAllSpaces(_ on: Bool) {
        updateNote { $0.showsOnAllSpaces = on }
        panel.apply(allSpaces: on)
        panel.orderFrontRegardless()
        refreshContent()
    }

    /// Excluding a note doesn't just stop future pushes — the store update makes the next
    /// sync pass archive whatever this note already has in Notion.
    private func setExcludedFromSync(_ on: Bool) {
        updateNote { $0.excludedFromNotionSync = on }
        store.syncHook?.noteTextDidChange(note.id)
        refreshContent()
    }

    private func setPaperSize(_ size: CGSize) {
        var frame = panel.frame
        let target = CGSize(width: size.width + Self.pad * 2, height: size.height + Self.pad * 2)
        // Grow downward from the existing top-left, which is where the eye expects it.
        frame.origin.y += frame.height - target.height
        frame.size = target
        panel.setFrame(Screens.clampToVisible(frame, preferring: note.displayUUID),
                       display: true, animate: true)
        backdrop?.rebuildMask()
        updateNote { $0.frame = panel.frame.insetBy(dx: Self.pad, dy: Self.pad) }
    }

    func reloadText() {
        cachedText = store.text(for: note.id)
        guard let text = cachedText, let storage = textView?.textStorage else { return }
        storage.setAttributedString(text)
        textView?.recomputeMarkers()
        textView?.needsDisplay = true
    }

    func focusEditor() {
        guard let textView else { return }
        panel.makeFirstResponder(textView)
    }

    /// Closes the window but keeps the note. Recoverable from the menu bar.
    func hide() {
        geometrySaveTask?.cancel()
        store.flush(note.id)
        updateNote { $0.isHidden = true }
        panel.orderOut(nil)
        panel.delegate = nil
        onClose(note.id)
    }

    func closeAndTrash() {
        // Before the note leaves the store: a geometry save still in its debounce would
        // otherwise land afterwards and write the note straight back out.
        geometrySaveTask?.cancel()
        store.flush(note.id)
        store.moveToTrash(note.id)
        panel.orderOut(nil)
        panel.delegate = nil
        onClose(note.id)
    }

    func reclamp() {
        let paper = panel.frame.insetBy(dx: Self.pad, dy: Self.pad)
        let clamped = Screens.clampToVisible(paper, preferring: note.displayUUID)
        guard clamped != paper else { return }
        panel.setFrame(clamped.insetBy(dx: -Self.pad, dy: -Self.pad), display: true)
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) { scheduleGeometrySave() }
    func windowDidResize(_ notification: Notification) { scheduleGeometrySave() }

    func windowDidBecomeKey(_ notification: Notification) {
        // Clicking a note should put the caret in it, not just raise the window.
        if panel.firstResponder === panel { focusEditor() }
    }

    private func scheduleGeometrySave() {
        geometrySaveTask?.cancel()
        geometrySaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            self.backdrop?.rebuildMask()
            self.updateNote {
                $0.frame = self.panel.frame.insetBy(dx: Self.pad, dy: Self.pad)
                $0.displayUUID = self.panel.screen.flatMap(Screens.uuid(for:))
            }
        }
    }
}
