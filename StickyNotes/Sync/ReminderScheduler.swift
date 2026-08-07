import AppKit
import Foundation
import Observation
import os
import UserNotifications

/// A reminder the system has actually accepted and is holding.
///
/// `fireAt` asks the trigger rather than remembering a date, so what the menu shows is the
/// OS's own answer to "when will this next go off" — including after a daily reminder has
/// already fired today and rolled to tomorrow.
struct ArmedReminder: Identifiable {
    let id: String
    let noteID: UUID
    /// The checklist item's own text — the notification's headline.
    let title: String
    /// The item's `@category:`, or the note's own title when it hasn't got one. The only
    /// other thing the notification says.
    let category: String
    let repeatsDaily: Bool
    let fingerprint: String
    let trigger: UNCalendarNotificationTrigger

    var fireAt: Date? { trigger.nextTriggerDate() }
}

/// Arms one macOS notification per checklist item carrying a `remind:` time.
///
/// **The OS owns the timing.** Every reminder is handed to `UNUserNotificationCenter` as a
/// calendar trigger and `usernotificationsd` decides when it fires. Nothing here sleeps,
/// polls, or holds a timer, and — the important part — nothing here writes a file.
///
/// The version this replaces did all three, and the file is what broke it. It recorded a
/// reminder when one was scheduled but never cleared the record once it fired, so the list
/// only ever grew; on every launch it re-armed every entry in that list, and for the ones
/// already in the past the "wait until then" was a negative interval, so they all went off
/// at once. Nine dead entries from a morning of testing meant nine notes yanked to the front
/// and nine alert sounds, every single launch. No amount of care in the diffing logic fixes
/// a design where the record of what is scheduled is kept somewhere that can disagree with
/// what is scheduled.
///
/// So the record *is* what is scheduled: `armed` is seeded at launch from the system's own
/// pending-request list and never from disk. Reconciling is a diff of note text against that
/// mirror. A reminder this app has forgotten about cannot exist, and one the system has
/// forgotten about cannot fire.
@MainActor
@Observable
final class ReminderScheduler: NoteSyncHook {

    static let noteIDKey = "noteID"
    private static let fingerprintKey = "fingerprint"
    private static let testIdentifier = "sticky-test-reminder"

    /// Same debounce as Notion sync, for the same reason: long enough that the text being
    /// read is the text that was typed.
    private static let debounce: Duration = .milliseconds(700)

    private let store: NoteStore
    private let log = Logger(subsystem: "com.vidhaan.stickynotes", category: "reminders")

    /// What the system is holding, mirrored so a reconcile can be a synchronous diff — which
    /// is what lets `flushPending()` do real work during a quit instead of starting an async
    /// task the process won't live long enough to finish.
    private var armed: [String: ArmedReminder] = [:]
    private var pending: [UUID: Task<Void, Never>] = [:]

    /// Soonest first. Drives the menu bar, and is the only way to see what is armed without
    /// a debugger — which the previous version's silence is exactly what made unfixable.
    private(set) var upcoming: [ArmedReminder] = []
    private(set) var authorization: UNAuthorizationStatus = .notDetermined

    init(store: NoteStore) {
        self.store = store
    }

    /// Asks for permission, adopts whatever survived the last run, then reconciles every
    /// note. That last step is what the old version never did: reminders only existed if you
    /// happened to edit their note in that session, so a `remind:` typed yesterday was simply
    /// never scheduled today.
    func start() async {
        StoreLocation.removeLegacyReminderState()
        await requestAuthorization()
        await adoptPendingRequests()
        reconcile(noteIDs: Set(store.notes.keys))
    }

    private func requestAuthorization() async {
        let center = UNUserNotificationCenter.current()
        do {
            _ = try await center.requestAuthorization(options: [.alert, .sound])
        } catch {
            log.error("notification authorization failed: \(error.localizedDescription, privacy: .public)")
        }
        authorization = await center.notificationSettings().authorizationStatus
        log.info("notification authorization status=\(self.authorization.rawValue, privacy: .public)")
    }

    /// Rebuilds the in-memory mirror from what the system is still holding from previous
    /// runs. Reading it back rather than trusting a file is the whole point.
    private func adoptPendingRequests() async {
        let requests = await UNUserNotificationCenter.current().pendingNotificationRequests()
        armed = [:]
        for request in requests {
            guard request.identifier != Self.testIdentifier,
                  let trigger = request.trigger as? UNCalendarNotificationTrigger,
                  let raw = request.content.userInfo[Self.noteIDKey] as? String,
                  let noteID = UUID(uuidString: raw),
                  let fingerprint = request.content.userInfo[Self.fingerprintKey] as? String
            else { continue }
            armed[request.identifier] = ArmedReminder(
                id: request.identifier,
                noteID: noteID,
                title: request.content.title,
                category: request.content.body,
                repeatsDaily: trigger.repeats,
                fingerprint: fingerprint,
                trigger: trigger)
        }
        log.info("adopted \(self.armed.count, privacy: .public) reminders from the system")
    }

    // MARK: - NoteSyncHook

    func noteTextDidChange(_ id: UUID) {
        pending[id]?.cancel()
        pending[id] = Task { [weak self] in
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled, let self else { return }
            self.pending[id] = nil
            self.reconcile(noteIDs: [id])
        }
    }

    func noteWasTrashed(_ id: UUID) {
        pending[id]?.cancel()
        pending[id] = nil
        reconcile(noteIDs: [id])
    }

    /// Flushes anything still waiting on its debounce. Called on quit, alongside the store's
    /// own flush and Notion's. Synchronous all the way to `add`/`remove`, so an edit made in
    /// the last fraction of a second before quitting still lands.
    func flushPending() {
        let ids = Array(pending.keys)
        for id in ids { pending[id]?.cancel(); pending[id] = nil }
        guard !ids.isEmpty else { return }
        reconcile(noteIDs: Set(ids))
    }

    // MARK: - The diff

    /// Replaces the reminders belonging to `noteIDs` with whatever their text now says.
    ///
    /// Deliberately does *not* skip the item the caret is sitting in, the way Notion sync
    /// does. Notion has to hold that line back because pushing it creates a real remote row
    /// that a half-typed title would pollute. A reminder costs nothing to get wrong for
    /// 700ms — it is replaced on the next keystroke and can't fire before its own wall-clock
    /// time regardless. Holding it back, on the other hand, meant that leaving the caret
    /// parked on the line you just typed scheduled nothing at all, including on quit.
    private func reconcile(noteIDs: Set<UUID>) {
        var desired: [String: ArmedReminder] = [:]
        // A note that is gone — trashed — must have its reminders withdrawn, so it stays in
        // scope with nothing desired. A note that is still here but whose text won't load is
        // a different situation entirely, and treating the two the same would silently cancel
        // live reminders over a transient read. That note drops out of scope instead, and its
        // reminders are left exactly as they are.
        var scope = noteIDs
        for noteID in noteIDs {
            guard let note = store.notes[noteID] else { continue }
            guard let text = store.currentText(for: noteID) else {
                scope.remove(noteID)
                continue
            }
            for todo in TodoParser.todos(in: text, note: note) {
                guard !todo.checked, let fireAt = todo.remindAt,
                      let reminder = Self.arm(todo, fireAt: fireAt)
                else { continue }
                desired[todo.id] = reminder
            }
        }

        let center = UNUserNotificationCenter.current()
        let scoped = armed.filter { scope.contains($0.value.noteID) }

        let stale = scoped.keys.filter { desired[$0] == nil }
        if !stale.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: Array(stale))
            for id in stale { armed[id] = nil }
        }

        for (id, reminder) in desired {
            // An unchanged reminder is left strictly alone. Re-adding it would replace the
            // request the system is already holding and restart a daily trigger's clock, so
            // a note edited every few seconds would keep resetting reminders that were fine.
            guard scoped[id]?.fingerprint != reminder.fingerprint else { continue }
            center.add(Self.request(for: reminder)) { [log] error in
                if let error {
                    log.error("failed to arm reminder: \(error.localizedDescription, privacy: .public)")
                }
            }
            armed[id] = reminder
        }

        refreshUpcoming()
        log.info("""
            reconciled \(noteIDs.count, privacy: .public) note(s): \
            \(desired.count, privacy: .public) wanted, \(stale.count, privacy: .public) removed, \
            \(self.armed.count, privacy: .public) armed total
            """)
    }

    private func refreshUpcoming() {
        upcoming = armed.values
            .filter { $0.fireAt != nil }
            .sorted { ($0.fireAt ?? .distantFuture) < ($1.fireAt ?? .distantFuture) }
    }

    /// Turns a parsed todo into a trigger, or `nil` when there is nothing to arm.
    ///
    /// A `remind:` with no `^date` repeats: a time with no day is a standing "at 8" rather
    /// than a one-off on whichever day it was typed, and matching on hour and minute alone is
    /// how the system expresses that — it works out the next occurrence itself, so a reminder
    /// typed at nine in the evening for eight o'clock simply lands tomorrow morning instead
    /// of resolving into this morning and being dropped.
    ///
    /// A dated reminder fires once, and one whose date has already passed is not armed at
    /// all: the user named that day, and quietly moving it to another one would be worse
    /// than not firing.
    private static func arm(_ todo: ParsedTodo, fireAt: Date) -> ArmedReminder? {
        let calendar = Calendar.current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireAt)
        guard let hour = parts.hour, let minute = parts.minute else { return nil }

        let matching: DateComponents
        if todo.remindRepeatsDaily {
            matching = DateComponents(hour: hour, minute: minute)
        } else {
            guard fireAt > Date() else { return nil }
            matching = DateComponents(
                year: parts.year, month: parts.month, day: parts.day, hour: hour, minute: minute)
        }

        let day = todo.remindRepeatsDaily
            ? "daily"
            : "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
        return ArmedReminder(
            id: todo.id,
            noteID: todo.noteID,
            title: todo.title,
            category: todo.category,
            repeatsDaily: todo.remindRepeatsDaily,
            // Everything that would change the notification, and nothing that wouldn't. This
            // is what makes "already armed correctly" cheap to recognise.
            fingerprint: "\(todo.title)|\(todo.category)|\(day)|\(hour):\(minute)",
            trigger: UNCalendarNotificationTrigger(
                dateMatching: matching, repeats: todo.remindRepeatsDaily))
    }

    private static func request(for reminder: ArmedReminder) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = reminder.title
        content.body = reminder.category
        content.sound = .default
        content.userInfo = [
            noteIDKey: reminder.noteID.uuidString,
            fingerprintKey: reminder.fingerprint,
        ]
        // Same identifier as the checklist item, so re-arming an edited reminder replaces the
        // old one rather than leaving it behind to fire alongside the new one.
        return UNNotificationRequest(
            identifier: reminder.id, content: content, trigger: reminder.trigger)
    }

    // MARK: - Diagnostics

    /// Fires a notification a few seconds from now, so the delivery path can be checked
    /// without waiting on a schedule.
    ///
    /// Worth its own menu item because the two halves fail separately and look identical from
    /// the outside. If this arrives, delivery works and any silence is a scheduling or parsing
    /// problem; if it doesn't, nothing about the schedule matters yet.
    func sendTestNotification() {
        let content = UNMutableNotificationContent()
        content.title = "Test reminder"
        content.body = "Reminders are working."
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: Self.testIdentifier,
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 3, repeats: false))
        UNUserNotificationCenter.current().add(request) { [log] error in
            if let error {
                log.error("test notification failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Opens System Settings at the Notifications pane, for when permission is the problem.
    func openNotificationSettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.notifications")
        else { return }
        NSWorkspace.shared.open(url)
    }
}
