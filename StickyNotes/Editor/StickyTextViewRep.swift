import AppKit
import SwiftUI

/// Bridges `StickyTextView` into SwiftUI.
///
/// The text is handed over exactly once, in `makeNSView`. It is deliberately *not* a
/// `Binding` that SwiftUI writes back on every keystroke — doing that resets the text
/// storage mid-edit and destroys the insertion point. Changes flow one way, out through
/// `onChange`.
struct StickyTextViewRep: NSViewRepresentable {
    let noteID: UUID
    let initialText: NSAttributedString?
    var appearance: NoteAppearance
    var onChange: (NSAttributedString) -> Void
    var onTextViewReady: (StickyTextView) -> Void = { _ in }

    /// Distance from the text view's edge to the first glyph:
    /// `textContainerInset.width` plus the container's `lineFragmentPadding`.
    static let textInset: CGFloat = 6 + 5

    func makeNSView(context: Context) -> NSScrollView {
        let textView = StickyTextView(usingTextLayoutManager: true)
        textView.paper = appearance
        textView.delegate = context.coordinator
        textView.isRichText = true
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.usesFindBar = true
        textView.isAutomaticQuoteSubstitutionEnabled = true
        textView.isAutomaticDashSubstitutionEnabled = true
        textView.isContinuousSpellCheckingEnabled = true
        textView.textContainerInset = NSSize(width: 6, height: 4)  // paired with textInset
        textView.insertionPointColor = appearance.ink.nsColor
        textView.typingAttributes = ParagraphKind.body.attributes(ink: appearance.ink.nsColor)

        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.size = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)

        if let initialText, initialText.length > 0 {
            textView.textStorage?.setAttributedString(initialText)
            textView.normalizeTodoIDs()
            textView.refreshTokenRendering()
        }

        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .allowed

        context.coordinator.textView = textView
        onTextViewReady(textView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? StickyTextView else { return }
        context.coordinator.onChange = onChange
        context.coordinator.appearance = appearance
        // Paper colour can change while the note is open; ink follows it.
        if textView.paper != appearance {
            textView.paper = appearance
            textView.reapplyInk()
            // Token colours are derived from the paper, so they have to be re-derived too.
            textView.refreshTokenRendering()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onChange: onChange, appearance: appearance)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var onChange: (NSAttributedString) -> Void
        var appearance: NoteAppearance
        weak var textView: StickyTextView?

        private let toolbar = SelectionToolbarController()
        private var observers: [NSObjectProtocol] = []

        init(onChange: @escaping (NSAttributedString) -> Void, appearance: NoteAppearance) {
            self.onChange = onChange
            self.appearance = appearance
            super.init()

            // The toolbar is a separate window, so it has to be dismissed by hand whenever
            // the note moves out from under it or stops being the focused window.
            // The toolbar is a child window, so it follows the note by itself. The only
            // thing that must dismiss it is the app going away.
            let token = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.toolbar.hide() }
            }
            observers.append(token)
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? StickyTextView,
                  let storage = textView.textStorage else { return }
            // Before the snapshot goes to the store, so what gets saved (and synced) already
            // has an id on every checklist line — including pasted ones.
            textView.normalizeTodoIDs()
            textView.recomputeMarkers()
            textView.refreshTokenRendering()
            textView.scheduleTodoReorder()
            textView.needsDisplay = true
            // Do NOT hide here: applying bold mutates text, which lands right back in this
            // method — hiding would dismiss the toolbar the moment you used it. Typing over
            // a selection empties it, and the selection callback takes care of that.
            syncToolbar(textView)
            onChange(NSAttributedString(attributedString: storage))
        }

        /// Keeps the gutter markers in sync when only the selection moves (the caret can
        /// land on a different paragraph without the text changing), and drives the
        /// floating formatting bar.
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? StickyTextView else { return }
            // Priority markers show only on the line being edited, so moving the caret is
            // itself a reason to re-derive what's visible.
            textView.refreshTokenRendering()
            textView.needsDisplay = true
            syncToolbar(textView)
        }

        /// Shown whenever there's something to format and the app is frontmost.
        ///
        /// Keyed on `NSApp.isActive` rather than the note being the key window: clicking the
        /// toolbar makes the note resign key by design, and that must not dismiss it.
        private func syncToolbar(_ textView: StickyTextView) {
            if textView.selectedRange().length > 0, NSApp.isActive {
                toolbar.update(for: textView, appearance: appearance)
            } else {
                toolbar.hide()
            }
        }
    }
}
