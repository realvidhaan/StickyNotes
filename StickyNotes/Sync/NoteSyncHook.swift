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
