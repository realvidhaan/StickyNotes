import AppKit
import SwiftUI

/// A borderless window that behaves like a desktop widget but is a real window, so it can
/// host a text caret.
///
/// Two deliberate choices, both load-bearing:
///
/// * `canBecomeKey` **must** be overridden to `true`. `NSPanel` returns `false` for
///   borderless windows by default, and without this typing silently does nothing.
///   (It is also why SwiftUI's `windowStyle(.plain)` cannot be used here.)
/// * `.nonactivatingPanel` is **not** in the style mask. A non-activating panel takes key
///   focus without activating the app, which leaves the menu bar owned by whatever app was
///   in front — so ⌘B and the whole Format menu would go to that app instead of the note.
final class NotePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// Each note owns its undo stack, so ⌘Z in one note never rewrites another.
    private let noteUndoManager = UndoManager()
    override var undoManager: UndoManager? { noteUndoManager }

    init(frame: CGRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false)

        isOpaque = false
        backgroundColor = .clear
        // Drawn in SwiftUI instead: AppKit's window shadow traces the opaque silhouette and
        // would need invalidateShadow() on every content change, which is unreliable for a
        // shape that resizes and has a bite taken out of its corner.
        hasShadow = false
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        isFloatingPanel = false
        animationBehavior = .utilityWindow
        isReleasedWhenClosed = false
        collectionBehavior = [.managed, .fullScreenAuxiliary, .participatesInCycle]
        minSize = Note.minSize
    }

    /// A non-floating note is meant to behave like a desktop widget: always behind every
    /// ordinary app window, never just "whatever was last active." `.normal` doesn't do
    /// that — it only tracks activation order, so the note pops in front of Obsidian, Claude,
    /// etc. the moment it's clicked. Pinning it just above the desktop-icon layer (the same
    /// trick `QuoteWidgets` uses) makes "behind everything" a property of the level itself,
    /// not of who was activated last.
    func apply(level floating: Bool) {
        level = floating
            ? .floating
            : NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
    }

    func apply(allSpaces: Bool) {
        collectionBehavior = allSpaces
            ? [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            : [.managed, .fullScreenAuxiliary, .participatesInCycle]
    }
}
