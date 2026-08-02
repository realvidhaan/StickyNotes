import AppKit
import SwiftUI

/// Everything you can do to a note, behind the three-dot button.
///
/// This is the note's only complete formatting surface, so it has to be reliable. It builds
/// a real `NSMenu` rather than a SwiftUI `Menu`: inside a borderless panel, SwiftUI's
/// `.menuStyle(.borderlessButton)` swallows a custom label entirely, and native menus give
/// working submenus and key equivalents for free.
struct NoteMenu: NSViewRepresentable {
    let appearance: NoteAppearance
    /// Resolved lazily — the text view only exists once the editor has been made.
    var textView: () -> StickyTextView?
    var onAppearanceChange: (NoteAppearance) -> Void
    var onSizeChange: (CGSize) -> Void
    var isFloating: Bool
    var onFloatingChange: (Bool) -> Void
    var allSpaces: Bool
    var onAllSpacesChange: (Bool) -> Void
    var excludedFromSync: Bool
    var onExcludedFromSyncChange: (Bool) -> Void
    var onDelete: () -> Void

    func makeNSView(context: Context) -> DotsButton {
        let button = DotsButton()
        button.coordinator = context.coordinator
        button.dotColor = appearance.chrome.nsColor
        button.toolTip = "Note options"
        return button
    }

    func updateNSView(_ button: DotsButton, context: Context) {
        context.coordinator.owner = self
        button.dotColor = appearance.chrome.nsColor
        button.needsDisplay = true
    }

    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }

    // MARK: - The button

    final class DotsButton: NSView {
        var coordinator: Coordinator?
        var dotColor: NSColor = .secondaryLabelColor

        override var intrinsicContentSize: NSSize { NSSize(width: 26, height: 18) }
        override var isFlipped: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            dotColor.withAlphaComponent(0.65).setFill()
            let d: CGFloat = 4, gap: CGFloat = 3
            let total = d * 3 + gap * 2
            var x = (bounds.width - total) / 2
            let y = (bounds.height - d) / 2
            for _ in 0..<3 {
                NSBezierPath(ovalIn: NSRect(x: x, y: y, width: d, height: d)).fill()
                x += d + gap
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard let menu = coordinator?.buildMenu() else { return }
            menu.popUp(positioning: nil,
                       at: NSPoint(x: 0, y: bounds.maxY + 4),
                       in: self)
        }
    }

    // MARK: - Menu construction

    @MainActor
    final class Coordinator: NSObject {
        var owner: NoteMenu

        init(owner: NoteMenu) { self.owner = owner }

        /// Ink swatches. Deliberately muted — a sticky note is not a highlighter set.
        private static let inks: [(String, RGBA)] = [
            ("Ink", RGBA(0x1B1B1B)),
            ("Graphite", RGBA(0x5B5F66)),
            ("Crimson", RGBA(0x9B1C31)),
            ("Amber", RGBA(0xA96A00)),
            ("Forest", RGBA(0x1F6F43)),
            ("Ocean", RGBA(0x1C5D93)),
            ("Violet", RGBA(0x5B3A9B)),
        ]

        func buildMenu() -> NSMenu {
            let menu = NSMenu()

            menu.addItem(header("Style"))
            add(menu, "Body", key: "0", mods: [.command, .option]) { $0.setKind(.body, toggle: false) }
            add(menu, "Heading", key: "1", mods: [.command, .option]) { $0.setKind(.h1) }
            add(menu, "Bulleted List", key: "8", mods: [.command, .shift]) { $0.setKind(.bullet) }
            add(menu, "Checklist", key: "l", mods: [.command, .shift]) { $0.setKind(.todo) }

            menu.addItem(.separator())
            add(menu, "Bold", key: "b") { $0.toggleTrait(.boldFontMask) }
            add(menu, "Italic", key: "i") { $0.toggleTrait(.italicFontMask) }
            add(menu, "Underline", key: "u") { $0.toggleLineAttribute(.underlineStyle) }
            add(menu, "Strikethrough", key: "x", mods: [.command, .shift]) {
                $0.toggleLineAttribute(.strikethroughStyle)
            }

            menu.addItem(.separator())
            add(menu, "Indent", key: "\t") { $0.changeIndent(by: 1) }
            add(menu, "Outdent", key: "\t", mods: [.shift]) { $0.changeIndent(by: -1) }

            menu.addItem(.separator())

            let fonts = NSMenu()
            for family in Typography.menuFamilies {
                add(fonts, family) { $0.applyFontFamily(family) }
            }
            menu.setSubmenu(fonts, for: submenuItem(menu, "Font"))

            let sizes = NSMenu()
            for size in Typography.menuSizes {
                add(sizes, "\(Int(size)) pt") { $0.applyFontSize(size) }
            }
            menu.setSubmenu(sizes, for: submenuItem(menu, "Text Size"))

            let colors = NSMenu()
            for (name, rgba) in Self.inks {
                let item = add(colors, name) { $0.applyTextColor(rgba.nsColor) }
                item.image = Self.swatch(rgba.nsColor)
            }
            colors.addItem(.separator())
            add(colors, "Match Paper") { $0.resetTextColor() }
            menu.setSubmenu(colors, for: submenuItem(menu, "Text Color"))

            let papers = NSMenu()
            for preset in NoteAppearance.presets {
                let item = NSMenuItem(title: preset.name,
                                      action: #selector(pickPaper(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = preset.name
                item.image = Self.swatch(preset.paperBottom.nsColor)
                item.state = preset.name == owner.appearance.name ? .on : .off
                papers.addItem(item)
            }
            menu.setSubmenu(papers, for: submenuItem(menu, "Note Color"))

            let sizesMenu = NSMenu()
            for preset in Note.SizePreset.allCases {
                let item = NSMenuItem(title: preset.title,
                                      action: #selector(pickSize(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = preset.rawValue
                sizesMenu.addItem(item)
            }
            menu.setSubmenu(sizesMenu, for: submenuItem(menu, "Note Size"))

            menu.addItem(.separator())

            let float = NSMenuItem(title: "Keep on Top",
                                   action: #selector(toggleFloating), keyEquivalent: "")
            float.target = self
            float.state = owner.isFloating ? .on : .off
            menu.addItem(float)

            let spaces = NSMenuItem(title: "Show on All Spaces",
                                    action: #selector(toggleAllSpaces), keyEquivalent: "")
            spaces.target = self
            spaces.state = owner.allSpaces ? .on : .off
            menu.addItem(spaces)

            // Only worth showing once there's a Notion to sync with.
            if NotionConfig.isConfigured {
                menu.addItem(.separator())

                let exclude = NSMenuItem(title: "Exclude from Notion Sync",
                                         action: #selector(toggleExcluded), keyEquivalent: "")
                exclude.target = self
                exclude.state = owner.excludedFromSync ? .on : .off
                exclude.toolTip = "Keep this note's checklist items out of Notion entirely."
                menu.addItem(exclude)

                let open = NSMenuItem(title: "Open in Notion",
                                      action: #selector(openInNotion), keyEquivalent: "")
                open.target = self
                open.isEnabled = NotionConfig.databaseURL != nil
                menu.addItem(open)
            }

            menu.addItem(.separator())
            let delete = NSMenuItem(title: "Delete Note",
                                    action: #selector(deleteNote), keyEquivalent: "")
            delete.target = self
            menu.addItem(delete)

            return menu
        }

        // MARK: Item helpers

        private func header(_ title: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        }

        private func submenuItem(_ menu: NSMenu, _ title: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            menu.addItem(item)
            return item
        }

        /// Actions that operate on the editor. Stored as boxed closures so the whole menu
        /// stays declarative instead of needing one `@objc` method per command.
        @discardableResult
        private func add(_ menu: NSMenu, _ title: String, key: String = "",
                         mods: NSEvent.ModifierFlags = [.command],
                         _ action: @escaping (StickyTextView) -> Void) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(runAction(_:)), keyEquivalent: key)
            if !key.isEmpty { item.keyEquivalentModifierMask = mods }
            item.target = self
            item.representedObject = ActionBox(action)
            menu.addItem(item)
            return item
        }

        private final class ActionBox {
            let run: (StickyTextView) -> Void
            init(_ run: @escaping (StickyTextView) -> Void) { self.run = run }
        }

        @objc private func runAction(_ sender: NSMenuItem) {
            guard let box = sender.representedObject as? ActionBox,
                  let view = owner.textView() else { return }
            box.run(view)
        }

        @objc private func pickPaper(_ sender: NSMenuItem) {
            guard let name = sender.representedObject as? String,
                  let preset = NoteAppearance.presets.first(where: { $0.name == name })
            else { return }
            owner.onAppearanceChange(preset)
        }

        @objc private func pickSize(_ sender: NSMenuItem) {
            guard let raw = sender.representedObject as? String,
                  let preset = Note.SizePreset(rawValue: raw) else { return }
            owner.onSizeChange(preset.size)
        }

        @objc private func toggleFloating() { owner.onFloatingChange(!owner.isFloating) }

        @objc private func toggleAllSpaces() { owner.onAllSpacesChange(!owner.allSpaces) }

        @objc private func toggleExcluded() {
            owner.onExcludedFromSyncChange(!owner.excludedFromSync)
        }

        @objc private func openInNotion() {
            guard let url = NotionConfig.databaseURL else { return }
            NSWorkspace.shared.open(url)
        }

        @objc private func deleteNote() {
            owner.onDelete()
        }

        private static func swatch(_ color: NSColor) -> NSImage {
            let size = NSSize(width: 12, height: 12)
            return NSImage(size: size, flipped: false) { rect in
                color.setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
                NSColor.black.withAlphaComponent(0.15).setStroke()
                NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).stroke()
                return true
            }
        }
    }
}
