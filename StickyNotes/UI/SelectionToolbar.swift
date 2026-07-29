import AppKit
import SwiftUI

/// The floating formatting bar that appears over a text selection.
///
/// It lives in its own borderless panel rather than inside the note, so it can overhang the
/// note's edges without being clipped by the paper silhouette.
///
/// The panel is `.nonactivatingPanel` with `canBecomeKey` false — the exact opposite of the
/// note window. A toolbar that took key focus would deselect the very text it formats.
@MainActor
final class SelectionToolbarController {
    private var panel: NSPanel?
    private weak var textView: StickyTextView?
    private var appearance: NoteAppearance = .pink

    private static let size = NSSize(width: 236, height: 34)
    private static let gap: CGFloat = 8

    func update(for textView: StickyTextView, appearance: NoteAppearance) {
        self.textView = textView
        self.appearance = appearance

        guard let anchor = textView.selectionRectOnScreen() else {
            hide()
            return
        }
        show(above: anchor)
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func show(above anchor: NSRect) {
        let panel = existingPanel()
        // Prefer above the selection; flip below when there's no room (top of screen).
        var origin = NSPoint(
            x: anchor.midX - Self.size.width / 2,
            y: anchor.maxY + Self.gap)
        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) })
            ?? NSScreen.main {
            let visible = screen.visibleFrame
            if origin.y + Self.size.height > visible.maxY {
                origin.y = anchor.minY - Self.size.height - Self.gap
            }
            origin.x = min(max(origin.x, visible.minX + 6),
                           visible.maxX - Self.size.width - 6)
        }
        panel.setFrame(NSRect(origin: origin, size: Self.size), display: true)
        // A child window rides along with the note, so dragging or raising the note keeps
        // the toolbar attached instead of stranding it mid-screen.
        if let host = textView?.window, panel.parent !== host {
            panel.parent?.removeChildWindow(panel)
            host.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
    }

    private func existingPanel() -> NSPanel {
        // Content is built once: rebuilding it on every reposition would tear down the
        // buttons mid-click.
        if let panel { return panel }

        let panel = NonKeyPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.animationBehavior = .utilityWindow
        self.panel = panel
        refreshContent(of: panel)
        return panel
    }

    private func refreshContent(of panel: NSPanel) {
        panel.contentView = FirstMouseHostingView(rootView: SelectionToolbarView(
            appearance: appearance,
            action: { [weak self] action in
                guard let view = self?.textView else { return }
                action(view)
                // Formatting keeps the selection, so keep the bar where it is.
                if let view = self?.textView, let appearance = self?.appearance {
                    self?.update(for: view, appearance: appearance)
                }
            }))
    }

    /// Never becomes key, so the note keeps its selection while you click the toolbar.
    private final class NonKeyPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    /// Delivers the very first click straight to the buttons.
    ///
    /// `acceptsFirstMouse` is false by default, so a click on a non-key window is consumed
    /// to activate it instead of reaching the control. Since this panel *never* becomes key,
    /// every click is a first click — without this the toolbar looks alive but does nothing.
    private final class FirstMouseHostingView<V: View>: NSHostingView<V> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}

private struct SelectionToolbarView: View {
    let appearance: NoteAppearance
    var action: (@escaping (StickyTextView) -> Void) -> Void

    var body: some View {
        HStack(spacing: 1) {
            button("bold", "Bold") { $0.toggleTrait(.boldFontMask) }
            button("italic", "Italic") { $0.toggleTrait(.italicFontMask) }
            button("underline", "Underline") { $0.toggleLineAttribute(.underlineStyle) }
            button("strikethrough", "Strikethrough") { $0.toggleLineAttribute(.strikethroughStyle) }

            Divider().frame(height: 16).padding(.horizontal, 3)

            button("textformat.size.larger", "Heading") { $0.setKind(.h1) }
            button("list.bullet", "Bulleted list") { $0.setKind(.bullet) }
            button("checklist", "Checklist") { $0.setKind(.todo) }

            Divider().frame(height: 16).padding(.horizontal, 3)

            button("link", "Add link") { $0.addLinkToSelection() }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(.white.opacity(0.16), lineWidth: 0.5)
        )
    }

    private func button(_ symbol: String, _ help: String,
                        _ run: @escaping (StickyTextView) -> Void) -> some View {
        Button { action(run) } label: {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
