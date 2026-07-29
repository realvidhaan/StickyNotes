import AppKit
import SwiftUI

@main
struct StickyNotesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra("Sticky Notes", systemImage: "note.text") {
            Button("New Note") { delegate.controller?.newNote() }
                .keyboardShortcut("n", modifiers: [.command, .control, .option])

            Divider()

            // The note list is the only route back to a hidden note, so it always shows
            // every note — not just the visible ones.
            if let controller = delegate.controller {
                let notes = controller.listedNotes()
                if notes.isEmpty {
                    Text("No notes yet")
                } else {
                    Section("Notes") {
                        ForEach(notes) { note in
                            Button {
                                controller.reveal(note.id)
                            } label: {
                                Text(note.title.isEmpty ? "Untitled note" : note.title)
                            }
                        }
                    }
                }

                let trashed = controller.trashedNotes()
                if !trashed.isEmpty {
                    Menu("Recently Deleted") {
                        ForEach(trashed) { note in
                            Button {
                                controller.restoreFromTrash(note.id)
                            } label: {
                                Text(note.title.isEmpty ? "Untitled note" : note.title)
                            }
                        }
                    }
                }
            }

            Divider()

            Button("Show All Notes") { delegate.controller?.showAll() }
            Button("Hide All Notes") { delegate.controller?.hideAll() }

            Divider()

            Button("Quit Sticky Notes") {
                delegate.store?.flushAll()
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var store: NoteStore?
    private(set) var controller: NoteWindowManager?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let store = NoteStore()
        store.loadAll()
        let controller = NoteWindowManager(store: store)
        self.store = store
        self.controller = controller

        store.sweepTrash()

        if store.notes.isEmpty {
            // First launch with nothing to show would otherwise look like a broken app: a
            // menu-bar icon and an empty desktop. The welcome note also teaches the two
            // things nothing else does — the ⋯ menu, and the markdown shortcuts.
            controller.newNote(seed: AppDelegate.welcomeNote())
        } else {
            controller.restoreAll()
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { controller.reclampAll() }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { store.flushAll() }
        }
    }

    /// Seeded on first launch. Written with the app's own paragraph attributes so it
    /// renders as a real heading, checklist and bullet list rather than plain text.
    static func welcomeNote() -> NSAttributedString {
        let ink = NoteAppearance.pink.ink.nsColor
        let doc = NSMutableAttributedString()
        func line(_ text: String, _ kind: ParagraphKind, checked: Bool = false) {
            var attributes = kind.attributes(ink: ink)
            if checked {
                attributes[.stickyChecked] = NSNumber(value: true)
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            doc.append(NSAttributedString(string: text + "\n", attributes: attributes))
        }
        line("Welcome", .h1)
        line("Click the \u{22EF} for colours, fonts and sizes", .todo, checked: true)
        line("Click a box to tick it off", .todo)
        line("Type \"- \" for a bullet, \"[] \" for a checkbox", .bullet)
        line("Return on an empty item leaves the list", .bullet)
        line("\u{2715} hides a note \u{2014} find it again in the menu bar.", .body)
        return doc
    }

    func applicationWillTerminate(_ notification: Notification) {
        store?.flushAll()
    }

    /// An accessory app has no Dock icon to click, so there is nothing to "reopen".
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        controller?.showAll()
        return true
    }
}
