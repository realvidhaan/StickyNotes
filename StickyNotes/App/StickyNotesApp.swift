import AppKit
import SwiftUI
import UserNotifications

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

            // Only appears when something is actually due — an always-empty menu item is
            // just noise on the days you're on top of things.
            if let controller = delegate.controller {
                let due = controller.dueTodos()
                if !due.isEmpty {
                    Divider()
                    Menu("Due & Overdue (\(due.count))") {
                        ForEach(due) { item in
                            Button {
                                controller.reveal(item.noteID)
                            } label: {
                                Text("\(item.isOverdue ? "⚠︎ " : "")\(item.title)  ·  \(Self.dueLabel(item.due))")
                            }
                        }
                    }
                }
            }

            // Always shown, even at zero — unlike "Due & Overdue" above, whose absence just
            // means a clear day. A reminder you typed and don't see listed here is the one
            // thing this menu exists to tell you, and an item that hides itself when the
            // count is zero can't say it.
            if let reminders = delegate.reminders {
                Divider()
                Menu("Reminders (\(reminders.upcoming.count))") {
                    // Only when the answer was actually "no". `.notDetermined` just means the
                    // prompt hasn't come back yet, and warning about that would be wrong for
                    // the first few seconds of every first launch.
                    if reminders.authorization == .denied {
                        Button("Notifications are turned off — Open Settings…") {
                            reminders.openNotificationSettings()
                        }
                        Divider()
                    }
                    ForEach(reminders.upcoming) { item in
                        Button {
                            delegate.controller?.reveal(item.noteID)
                        } label: {
                            Text("\(item.title)  ·  \(Self.reminderLabel(item))")
                        }
                    }
                    if !reminders.upcoming.isEmpty { Divider() }
                    Button("Send Test Notification") { reminders.sendTestNotification() }
                }
            }

            Divider()

            Button("Show All Notes") { delegate.controller?.showAll() }
            Button("Hide All Notes") { delegate.controller?.hideAll() }

            Divider()

            SettingsLink { Text("Notion Sync…") }

            Button("Quit Sticky Notes") {
                delegate.store?.flushAll()
                delegate.notionSync?.flushPending()
                delegate.reminders?.flushPending()
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .menuBarExtraStyle(.menu)

        // An `LSUIElement` app has no app menu, so there is no ⌘, to hang settings off —
        // a Settings scene reached by `SettingsLink` is the only route in.
        Settings {
            NotionSettingsView()
        }
    }

    /// Built once each. `DateFormatter` is expensive to construct, and this runs per item
    /// every time the menu is opened.
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("dMMM")
        return f
    }()

    private static func dueLabel(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? "today" : dayFormatter.string(from: date)
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("jmm")
        return f
    }()

    /// Spells out the time the system will actually fire, which is the point of showing this
    /// at all: `remind: 8` typed in the evening reading back as "tomorrow 8:00 AM" is how you
    /// find out the reminder was understood, instead of waiting for silence and guessing.
    private static func reminderLabel(_ item: ArmedReminder) -> String {
        guard let fireAt = item.fireAt else { return "not scheduled" }
        let calendar = Calendar.current
        let day: String
        if calendar.isDateInToday(fireAt) {
            day = "today"
        } else if calendar.isDateInTomorrow(fireAt) {
            day = "tomorrow"
        } else {
            day = dayFormatter.string(from: fireAt)
        }
        let time = timeFormatter.string(from: fireAt)
        return item.repeatsDaily ? "\(day) \(time), daily" : "\(day) \(time)"
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The Settings scene is built by SwiftUI outside the delegate's reach, and it needs
    /// the live coordinator to drive "Sync Now".
    private(set) static weak var shared: AppDelegate?

    private(set) var store: NoteStore?
    private(set) var controller: NoteWindowManager?
    private(set) var notionSync: NotionSyncCoordinator?
    private(set) var reminders: ReminderScheduler?
    /// Kept alive here — `store.syncHook` only holds it weakly.
    private var syncHookGroup: NoteSyncHookGroup?
    /// Likewise: `UNUserNotificationCenter.delegate` is a weak reference.
    private let notificationDelegate = NotificationDelegate()

    /// The notification delegate has to be in place before launching finishes, or a
    /// notification that was clicked to *start* the app is delivered before anything is
    /// listening and is silently lost.
    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = notificationDelegate
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self

        let store = NoteStore()
        store.loadAll()
        let controller = NoteWindowManager(store: store)
        self.store = store
        self.controller = controller

        let notionSync = NotionSyncCoordinator(store: store)
        let reminders = ReminderScheduler(store: store)
        let hookGroup = NoteSyncHookGroup([notionSync, reminders])
        store.syncHook = hookGroup
        self.notionSync = notionSync
        self.reminders = reminders
        self.syncHookGroup = hookGroup
        notificationDelegate.onOpenNote = { [weak controller] id in controller?.reveal(id) }
        // Reconciles anything a quit cut short mid-debounce. Diff-based, so a desktop
        // that's already in sync costs exactly zero API calls.
        notionSync.syncEverything()
        // The same idea for reminders, and the thing the old scheduler had no equivalent of:
        // without it a `remind:` typed in an earlier session was never armed again, so
        // reminders only existed for notes you happened to edit today.
        Task { await reminders.start() }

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
            // Built by hand rather than through `setKind`, so the id has to be minted here
            // too — otherwise the welcome note's items could never sync.
            if kind == .todo { attributes[.stickyTodoID] = UUID().uuidString }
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
        notionSync?.flushPending()
        reminders?.flushPending()
    }

    /// An accessory app has no Dock icon to click, so there is nothing to "reopen".
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        controller?.showAll()
        return true
    }
}
