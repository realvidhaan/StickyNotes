import Foundation

/// How the store tells something that a note changed.
///
/// Deliberately synchronous and free of any Notion vocabulary. `NoteStore` is main-actor
/// and synchronous by design (see its own doc comment); making it `await` a network call
/// would mean every keystroke waits on Notion. The hook returns immediately and whatever
/// implements it does its own asynchronous work.
@MainActor
protocol NoteSyncHook: AnyObject {
    func noteTextDidChange(_ id: UUID)
    func noteWasTrashed(_ id: UUID)
}

/// Fans `NoteStore`'s one hook slot out to several — Notion sync and the reminder scheduler
/// both need every text change, and the store only ever holds a single `syncHook`.
@MainActor
final class NoteSyncHookGroup: NoteSyncHook {
    private let hooks: [any NoteSyncHook]

    init(_ hooks: [any NoteSyncHook]) { self.hooks = hooks }

    func noteTextDidChange(_ id: UUID) { hooks.forEach { $0.noteTextDidChange(id) } }
    func noteWasTrashed(_ id: UUID) { hooks.forEach { $0.noteWasTrashed(id) } }
}
