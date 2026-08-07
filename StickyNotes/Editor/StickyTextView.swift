import AppKit

/// The note's text view.
///
/// Draws list markers (bullets, checkboxes) into a left gutter from TextKit 2 line-fragment
/// geometry, and hit-tests clicks against the same rects. Verified in the Phase 0 spike:
/// markers stay glued to their paragraph through reflow — editing a paragraph moves the
/// markers below it by whole line heights and leaves the ones above untouched.
final class StickyTextView: NSTextView {

    struct Marker {
        let rect: NSRect
        let paragraph: NSRange
        let kind: ParagraphKind
        let checked: Bool
        var priority: TodoPriority?
        var chips: [Chip] = []
    }

    /// The background drawn behind an inline token (`@work:`, `^fri`, `/hard`). One per line
    /// the token wraps onto, which is why it's a list rather than a rect.
    struct Chip {
        enum Role { case tag, due, effort(TodoEffort), remind }
        let role: Role
        let rect: NSRect
        let overdue: Bool
        /// Where the calendar mark is drawn: exactly over the `^` that was typed, which is
        /// hidden to make room. Borrowing the character's own space is what keeps the chip
        /// from having to reach left and clip the word in front of it.
        var glyphRect: NSRect?
    }

    var paper: NoteAppearance = .pink {
        didSet { needsDisplay = true }
    }

    private(set) var markers: [Marker] = []

    /// Set while a reorder animation is flying: the real text under it is hidden so the
    /// moving snapshots aren't doubled up by what they're standing in for.
    var hiddenRunRange: NSRange?

    var reorderTask: Task<Void, Never>?
    private var isNormalizingTodoIDs = false
    private var isCollapsingReminders = false
    private var focusObservers: [NSObjectProtocol] = []

    /// The todo whose paragraph the caret is actually editing right now — nil whenever the
    /// caret isn't genuinely active in a `.todo` line (unfocused, on the trailing empty
    /// line, or the paragraph isn't a checklist item). Sync uses this to hold a task back
    /// until the user has actually moved on from it, rather than pushing whatever is on the
    /// line the instant typing pauses.
    private(set) var activeTodoID: String?
    var onActiveTodoChange: ((String?) -> Void)?

    deinit { focusObservers.forEach(NotificationCenter.default.removeObserver) }

    // MARK: - Marker geometry

    private static let markerSide: CGFloat = 13

    func recomputeMarkers() {
        markers = []
        guard let layoutManager = textLayoutManager,
              let contentManager = layoutManager.textContentManager,
              let storage = textStorage, storage.length > 0,
              let container = textContainer
        else { return }

        layoutManager.ensureLayout(for: layoutManager.documentRange)

        // Use textContainerInset, NOT textContainerOrigin: the latter reports a stale value
        // until the container has tracked the view's width, which slides markers 5pt.
        let originX = textContainerInset.width + container.lineFragmentPadding
        let originY = textContainerInset.height
        let ns = storage.string as NSString

        layoutManager.enumerateTextLayoutFragments(
            from: layoutManager.documentRange.location,
            options: [.ensuresLayout, .ensuresExtraLineFragment]
        ) { fragment in
            let start = contentManager.offset(
                from: contentManager.documentRange.location,
                to: fragment.rangeInElement.location)
            guard start >= 0, let line = fragment.textLineFragments.first else { return true }

            let kind: ParagraphKind
            let indentLevel: Int
            let checked: Bool
            let paragraph: NSRange

            if start >= storage.length {
                // The extra line fragment for an empty trailing paragraph. It has no
                // characters, so its style lives in the typing attributes — without this a
                // freshly created list item shows no bullet until you type.
                guard typingKind.isList else { return true }
                kind = typingKind
                indentLevel = typingIndent
                checked = false
                paragraph = NSRange(location: storage.length, length: 0)
            } else {
                kind = storage.kind(at: start)
                guard kind.isList else { return true }
                indentLevel = storage.indent(at: start)
                checked = storage.isChecked(at: start)
                paragraph = ns.paragraphRange(for: NSRange(location: start, length: 0))
            }

            let frame = fragment.layoutFragmentFrame
            let side = Self.markerSide
            let indent = CGFloat(indentLevel) * ParagraphKind.indentWidth
            let rect = NSRect(
                x: originX + indent + 2,
                y: originY + frame.minY + (line.typographicBounds.height - side) / 2,
                width: side,
                height: side)

            markers.append(Marker(rect: rect, paragraph: paragraph, kind: kind, checked: checked))
            return true
        }

        // Token geometry needs `enumerateTextSegments`, which must not be run nested inside
        // the fragment enumeration above — so it gets a pass of its own.
        annotateTodoTokens(in: storage)
    }

    /// Fills in each checklist marker's priority and chip rects.
    private func annotateTodoTokens(in storage: NSTextStorage) {
        let ns = storage.string as NSString
        for index in markers.indices where markers[index].kind == .todo {
            let paragraph = markers[index].paragraph
            guard paragraph.length > 0,
                  NSMaxRange(paragraph) <= ns.length
            else { continue }

            let line = TodoSyntax.parse(ns.substring(with: paragraph).trimmingCharacters(in: .newlines))
            markers[index].priority = line.priority

            var chips: [Chip] = []
            if let tag = line.categoryRange {
                chips += chipRects(.tag, local: tag, in: paragraph, overdue: false)
            }
            if let due = line.dueRange {
                // The caret is always the token's first character; the word (`fri`, in
                // `^fri`) is everything after it. Positioned with a small gap before the
                // word rather than centered on the caret's own cramped little rect — the
                // same margin the reminder's alarm mark gets before its time.
                let word = NSRange(location: due.location + 1, length: due.length - 1)
                let wordChips = chipRects(.due, local: word, in: paragraph, overdue: line.isOverdue)
                if let first = wordChips.first {
                    let side: CGFloat = 10
                    let gap: CGFloat = 3
                    let glyphRect = NSRect(
                        x: first.rect.minX - gap - side, y: first.rect.midY - side / 2,
                        width: side, height: side)
                    let combined = Chip(
                        role: .due, rect: glyphRect.union(first.rect),
                        overdue: line.isOverdue, glyphRect: glyphRect)
                    chips += [combined] + wordChips.dropFirst()
                }
            }
            // Only ever drawn once `remind:` has collapsed into its one-character marker —
            // a live, still-being-typed `remind:` is left as plain text so there's
            // something to actually read while editing it. This is why the chip can be
            // exactly as simple as a due date's own: one hidden character, one glyph.
            if let value = line.remindValueRange, let trigger = line.remindTriggerRange,
               line.remindLabelRange == nil {
                let full = NSRange(location: trigger.location, length: NSMaxRange(value) - trigger.location)
                var remindChips = chipRects(.remind, local: full, in: paragraph, overdue: line.isOverdue)
                if !remindChips.isEmpty,
                   let markerRect = rects(for: NSRange(
                    location: paragraph.location + trigger.location, length: 1)).first {
                    remindChips[0].glyphRect = NSRect(
                        x: markerRect.midX - 5, y: markerRect.midY - 5, width: 10, height: 10)
                }
                chips += remindChips
            }
            if let effortRange = line.effortRange, let effort = line.effort {
                chips += chipRects(.effort(effort), local: effortRange, in: paragraph, overdue: false)
            }
            markers[index].chips = chips
        }
    }

    private func chipRects(
        _ role: Chip.Role, local: NSRange, in paragraph: NSRange, overdue: Bool
    ) -> [Chip] {
        let document = NSRange(location: paragraph.location + local.location, length: local.length)
        return rects(for: document).map { Chip(role: role, rect: $0, overdue: overdue) }
    }

    /// View-space rects covering a character range, one per line it spans.
    private func rects(for range: NSRange) -> [NSRect] {
        guard let layoutManager = textLayoutManager,
              let textRange = textRange(for: range)
        else { return [] }
        var result: [NSRect] = []
        layoutManager.enumerateTextSegments(in: textRange, type: .standard, options: []) {
            _, rect, _, _ in
            var rect = rect
            rect.origin.x += textContainerInset.width
            rect.origin.y += textContainerInset.height
            if rect.width > 0, rect.height > 0 { result.append(rect) }
            return true
        }
        return result
    }

    func textRange(for range: NSRange) -> NSTextRange? {
        guard let layoutManager = textLayoutManager,
              let contentManager = layoutManager.textContentManager,
              let start = contentManager.location(
                contentManager.documentRange.location, offsetBy: range.location),
              let end = contentManager.location(start, offsetBy: range.length)
        else { return nil }
        return NSTextRange(location: start, end: end)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        recomputeMarkers()
        let ink = paper.chrome.nsColor
        for marker in markers {
            // A line that a reorder animation is currently flying is drawn by its snapshot,
            // not by us — drawing both would ghost.
            if let hidden = hiddenRunRange,
               NSLocationInRange(marker.paragraph.location, hidden) { continue }

            drawChips(marker)
            switch marker.kind {
            case .todo:
                drawCheckbox(marker, ink: ink)
            case .bullet: drawBullet(marker, ink: ink)
            case .body, .h1: break
            }
        }
    }

    private func drawChips(_ marker: Marker) {
        for chip in marker.chips {
            let style: TodoChrome.Chip
            switch chip.role {
            case .tag: style = TodoChrome.tag(on: paper)
            case .due: style = TodoChrome.due(on: paper, overdue: chip.overdue)
            case .effort(let effort): style = TodoChrome.effort(effort, on: paper)
            case .remind: style = TodoChrome.due(on: paper, overdue: chip.overdue)
            }

            let rect = chip.rect.insetBy(dx: -3, dy: -0.5)
            style.fill.setFill()
            NSBezierPath(roundedRect: rect,
                         xRadius: TodoChrome.chipRadius,
                         yRadius: TodoChrome.chipRadius).fill()

            guard let glyphRect = chip.glyphRect else { continue }
            let glyph: NSImage?
            switch chip.role {
            case .remind: glyph = TodoChrome.alarmGlyph(tinted: style.text)
            default: glyph = TodoChrome.calendarGlyph(tinted: style.text)
            }
            // This view is flipped; `respectFlipped` is what keeps the icon upright.
            glyph?.draw(in: glyphRect, from: .zero, operation: .sourceOver,
                        fraction: 1, respectFlipped: true, hints: nil)
        }
    }


    private func drawCheckbox(_ marker: Marker, ink: NSColor) {
        let path = NSBezierPath(roundedRect: marker.rect, xRadius: 3.5, yRadius: 3.5)
        path.lineWidth = 1.6
        // Priority colours the box itself rather than adding a separate dot: the margin to
        // the left of the box belongs to the text container and gets clipped, and one
        // element carrying the signal beats two competing for 4pt of space.
        if !marker.checked, let priority = marker.priority {
            path.lineWidth = 2
            TodoChrome.priority(priority, on: paper).setStroke()
            path.stroke()
            return
        }
        if marker.checked {
            ink.withAlphaComponent(0.85).setFill()
            path.fill()
            let box = marker.rect
            let tick = NSBezierPath()
            tick.move(to: NSPoint(x: box.minX + 3.0, y: box.midY))
            tick.line(to: NSPoint(x: box.midX - 0.6, y: box.maxY - 3.6))
            tick.line(to: NSPoint(x: box.maxX - 2.6, y: box.minY + 3.6))
            tick.lineWidth = 1.8
            tick.lineCapStyle = .round
            tick.lineJoinStyle = .round
            paper.paperTop.nsColor.setStroke()
            tick.stroke()
        } else {
            ink.withAlphaComponent(0.42).setStroke()
            path.stroke()
        }
    }

    private func drawBullet(_ marker: Marker, ink: NSColor) {
        let d: CGFloat = 5
        let dot = NSRect(
            x: marker.rect.midX - d / 2,
            y: marker.rect.midY - d / 2,
            width: d, height: d)
        ink.withAlphaComponent(0.6).setFill()
        NSBezierPath(ovalIn: dot).fill()
    }

    // MARK: - Interaction

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        recomputeMarkers()
        // Generous hit slop — a 13pt box is a small target.
        if let hit = markers.first(where: {
            $0.kind == .todo && $0.rect.insetBy(dx: -6, dy: -5).contains(point)
        }) {
            toggleChecked(paragraph: hit.paragraph, to: !hit.checked)
            return
        }
        super.mouseDown(with: event)
    }

    /// Marks a todo done: sets the flag and strikes the text through.
    ///
    /// Routed through `shouldChangeText`/`didChangeText` so it lands on the text view's own
    /// undo manager — ⌘Z undoes a checkbox click for free.
    func toggleChecked(paragraph: NSRange, to checked: Bool) {
        guard let storage = textStorage else { return }
        guard shouldChangeText(in: paragraph, replacementString: nil) else { return }
        storage.beginEditing()
        if checked {
            storage.addAttribute(.stickyChecked, value: NSNumber(value: true), range: paragraph)
            storage.addAttribute(.strikethroughStyle,
                                 value: NSUnderlineStyle.single.rawValue, range: paragraph)
        } else {
            storage.removeAttribute(.stickyChecked, range: paragraph)
            storage.removeAttribute(.strikethroughStyle, range: paragraph)
        }
        storage.endEditing()
        didChangeText()
        recomputeMarkers()
        needsDisplay = true
        // Snappier than the typing debounce: a click is a deliberate act, and the item
        // sinking to the bottom is the feedback that it registered.
        scheduleTodoReorder(after: .milliseconds(220))
    }

    /// Convert every paragraph touched by the selection to `kind`.
    ///
    /// With `toggle` on (menu and keyboard shortcuts), applying the kind a paragraph already
    /// has reverts it to `.body` — that's how you get *out* of a checklist. Markdown
    /// shortcuts pass `toggle: false` because they always mean "become this".
    func setKind(_ kind: ParagraphKind, toggle: Bool = true, checked: Bool = false) {
        let caret = caretParagraph()
        let selection = selectedRange()

        // An empty paragraph — including an empty note, and the empty line left after a
        // Return — has no characters to attribute, so the kind lives in the typing
        // attributes. Falling through here would clamp back into the *previous* paragraph
        // and restyle the wrong line.
        if selection.length == 0, caret.range == nil {
            let target = (toggle && caret.kind == kind) ? ParagraphKind.body : kind
            var attributes = target.attributes(
                indent: target.isList ? caret.indent : 0, ink: paper.ink.nsColor)
            // The paragraph has no characters yet, so its identity has to ride along in the
            // typing attributes until the first one is typed.
            if target == .todo { attributes[.stickyTodoID] = UUID().uuidString }
            typingAttributes = attributes
            recomputeMarkers()
            needsDisplay = true
            return
        }

        guard let storage = textStorage, storage.length > 0 else { return }
        let paragraphs = storage.paragraphRanges(intersecting: selection)
        guard let first = paragraphs.first else { return }

        let target = (toggle && storage.kind(at: first.location) == kind) ? .body : kind
        let covering = NSRange(
            location: first.location,
            length: (paragraphs.last!.location + paragraphs.last!.length) - first.location)
        guard shouldChangeText(in: covering, replacementString: nil) else { return }

        storage.beginEditing()
        for paragraph in paragraphs {
            let indent = storage.indent(at: paragraph.location)
            let ink = paper.ink.nsColor
            let wasTodo = storage.kind(at: paragraph.location) == .todo
            storage.addAttributes(target.attributes(indent: indent, ink: ink), range: paragraph)
            if target == .todo {
                // A paragraph that was already a todo keeps the id it has: re-applying the
                // kind to an existing item must not orphan the Notion row it owns. The
                // selection can legitimately mix both, so this is decided per paragraph.
                if !wasTodo || storage.todoID(at: paragraph.location) == nil {
                    storage.addAttribute(.stickyTodoID, value: UUID().uuidString, range: paragraph)
                }
            } else {
                // Dropping out of a checklist is what tells sync to archive the row.
                storage.removeAttribute(.stickyTodoID, range: paragraph)
                storage.removeAttribute(.stickyChecked, range: paragraph)
                storage.removeAttribute(.strikethroughStyle, range: paragraph)
            }
        }
        if target == .todo, checked {
            for paragraph in paragraphs {
                storage.addAttribute(.stickyChecked, value: NSNumber(value: true), range: paragraph)
                storage.addAttribute(.strikethroughStyle,
                                     value: NSUnderlineStyle.single.rawValue, range: paragraph)
            }
        }
        storage.endEditing()
        didChangeText()
        var typing = target.attributes(
            indent: storage.indent(at: first.location), ink: paper.ink.nsColor)
        // Carry the caret paragraph's own id, so typing on into it doesn't mint a second.
        if target == .todo, let id = storage.todoID(at: first.location) {
            typing[.stickyTodoID] = id
        }
        typingAttributes = typing
        recomputeMarkers()
        needsDisplay = true
    }

    // MARK: - Todo identity

    /// Colours the inline tokens without touching the document.
    ///
    /// Rendering attributes are exactly the right tool here: they are presentation-only, so
    /// the blue never gets archived into the note, never survives into an RTF export, and
    /// never has to be stripped back out when the token is edited away.
    func refreshTokenRendering() {
        guard let layoutManager = textLayoutManager, let storage = textStorage else { return }
        if storage.length > 0 { collapseCommittedReminders() }
        layoutManager.setRenderingAttributes([:], for: layoutManager.documentRange)
        guard storage.length > 0 else {
            setActiveTodoID(nil)
            return
        }

        let ns = storage.string as NSString
        // The paragraph the caret is in keeps its markers visible, so they stay findable
        // and deletable. Everywhere else they've said what they had to say — including the
        // caret's own line once the editor loses focus, or a note you merely clicked
        // through would keep showing them from across the desktop.
        let editing = editingParagraphRange(in: storage) ?? NSRange(location: NSNotFound, length: 0)

        setActiveTodoID(
            editing.location != NSNotFound && storage.kind(at: editing.location) == .todo
                ? storage.todoID(at: editing.location) : nil)

        // A reorder animation hides the real text underneath its flying snapshots; marker
        // rendering has nothing to draw against until it resolves, but the active-todo
        // tracking above still has to run so leaving the line isn't missed mid-animation.
        guard hiddenRunRange == nil else { return }

        for paragraph in storage.paragraphRanges(
            intersecting: NSRange(location: 0, length: storage.length)
        ) {
            guard storage.kind(at: paragraph.location) == .todo, paragraph.length > 0 else { continue }
            let text = ns.substring(with: paragraph).trimmingCharacters(in: .newlines)
            let line = TodoSyntax.parse(text)
            let isEditing = NSEqualRanges(paragraph, editing)

            if let range = line.categoryRange {
                tint(TodoChrome.tag(on: paper).text, local: range, in: paragraph)
            }
            if let range = line.effortRange, let effort = line.effort {
                tint(TodoChrome.effort(effort, on: paper).text, local: range, in: paragraph)
            }
            if let range = line.dueRange {
                // The `^` itself goes transparent — the calendar mark is drawn in its place.
                tint(.clear, local: NSRange(location: range.location, length: 1), in: paragraph)
                tint(TodoChrome.due(on: paper, overdue: line.isOverdue).text,
                     local: NSRange(location: range.location + 1, length: range.length - 1),
                     in: paragraph)
            }
            // A live `remind:` is left fully visible as plain text — there's nothing to
            // tint until the editor collapses it, at which point `remindLabelRange` goes
            // nil and this exactly mirrors a due date's own caret-hiding.
            if let value = line.remindValueRange, let trigger = line.remindTriggerRange,
               line.remindLabelRange == nil {
                tint(.clear, local: NSRange(location: trigger.location, length: 1), in: paragraph)
                tint(TodoChrome.due(on: paper, overdue: line.isOverdue).text, local: value, in: paragraph)
            }
            if let range = line.priorityRange, let priority = line.priority {
                if isEditing {
                    tint(TodoChrome.priority(priority, on: paper), local: range, in: paragraph)
                } else {
                    // Once you've left the line the bangs are just noise — the checkbox is
                    // already carrying the colour. Swallow the space in front of them too,
                    // so the line doesn't end in a gap where they used to be.
                    var hidden = range
                    if hidden.location > 0,
                       (text as NSString).character(at: hidden.location - 1) == unichar(UInt8(ascii: " ")) {
                        hidden.location -= 1
                        hidden.length += 1
                    }
                    tint(.clear, local: hidden, in: paragraph)
                }
            }
        }
    }

    /// The checklist paragraph actually being edited right now, or `nil` when nothing in
    /// this note qualifies — unfocused, or the caret parked on the trailing empty line.
    /// Shared by rendering and by `collapseCommittedReminders`, so both agree on exactly
    /// which paragraph still counts as "being typed".
    private func editingParagraphRange(in storage: NSTextStorage) -> NSRange? {
        guard storage.length > 0 else { return nil }
        let ns = storage.string as NSString
        // Being the window's first responder isn't enough: that stays true after the window
        // resigns key, so a note left focused would keep showing its markers while you work
        // somewhere else entirely.
        guard window?.isKeyWindow == true, window?.firstResponder === self else { return nil }
        let caret = selectedRange().location
        let onEmptyTrailingLine = caret >= storage.length && ns.character(at: storage.length - 1) == 10
        // The caret sits on the empty paragraph after a trailing newline, which has no
        // characters of its own — clamping would probe the line above and light its
        // markers back up, so nothing is active instead.
        guard !onEmptyTrailingLine else { return nil }
        return ns.paragraphRange(for: NSRange(location: min(caret, storage.length - 1), length: 0))
    }

    /// Turns a finished `remind: <time>` into its permanent, compact form the moment you
    /// move on from the line that spelled it out — replacing the trigger character and the
    /// literal keyword with `TodoSyntax.remindMarker`, which every future parse, Notion
    /// push, and reminder schedule keeps reading exactly the same way.
    ///
    /// This has to be a real edit rather than a rendering trick: hiding seven-odd characters
    /// of "remind:" still leaves them occupying their own width on the line (this never
    /// rewrites what was typed elsewhere, but a hidden multi-character word is not the same
    /// as a hidden single caret), and no amount of clever colouring closes a gap that wide.
    /// Collapsing down to one marker character is what lets the alarm mark hide exactly the
    /// way a due date's own caret already does — one character, no leftover space.
    @discardableResult
    func collapseCommittedReminders() -> Bool {
        // A reorder animation is showing snapshots of the old text in place of the real
        // thing — mutating storage underneath it would desync what's on screen from what's
        // actually there until the animation resolves.
        guard let storage = textStorage, storage.length > 0,
              !isCollapsingReminders, hiddenRunRange == nil
        else { return false }
        let editing = editingParagraphRange(in: storage)
        let ns = storage.string as NSString
        var fixes: [(range: NSRange, replacement: String)] = []

        for paragraph in storage.paragraphRanges(intersecting: NSRange(location: 0, length: storage.length)) {
            guard storage.kind(at: paragraph.location) == .todo, paragraph.length > 0 else { continue }
            if let editing, NSEqualRanges(paragraph, editing) { continue }

            let raw = ns.substring(with: paragraph).trimmingCharacters(in: .newlines)
            let line = TodoSyntax.parse(raw)
            // `remindLabelRange` is only ever non-nil for the live, still-spelled-out form —
            // an already-collapsed line has nothing left to do here.
            guard let label = line.remindLabelRange, let trigger = line.remindTriggerRange else { continue }
            // Standalone (`^remind:`), the trigger is the caret itself, and it goes too —
            // nothing else needs it. Combined (`^date remind:`), the trigger is the space
            // separating the due date from `remind:`, and it has to survive untouched: a
            // due date's own word-scan stops at the first space it finds, and collapsing
            // that space away would leave the marker sitting directly against the date word
            // with nothing between them — swallowed straight into the date as if it were
            // one more character of it.
            let local = line.dueRange != nil
                ? label
                : NSRange(location: trigger.location, length: NSMaxRange(label) - trigger.location)
            fixes.append((
                NSRange(location: paragraph.location + local.location, length: local.length),
                TodoSyntax.remindMarker))

            // A bare `8` means either eight in the morning or eight at night, and which one
            // depends on when you're asking — so leaving it bare would let the *same* line
            // resolve differently later. It genuinely does: a daily `remind: 8` settled as
            // 8pm would re-read as 8am the moment the clock passed 8pm, silently moving the
            // reminder twelve hours. Committing the line is the one moment there is a right
            // answer, so it gets written down, in the text, where it is also finally visible.
            guard line.remindHourIsAmbiguous, let value = line.remindValueRange,
                  let resolved = TodoParser.remindAt(
                      due: line.due, hour: line.remindHour, minute: line.remindMinute,
                      ambiguousHour: true, explicitDay: line.dueRange != nil)
            else { continue }
            let parts = Calendar.current.dateComponents([.hour, .minute], from: resolved)
            guard let hour = parts.hour, let minute = parts.minute else { continue }
            fixes.append((
                NSRange(location: paragraph.location + value.location, length: value.length),
                TodoSyntax.normalizedTime(hour: hour, minute: minute)))
        }
        guard !fixes.isEmpty else { return false }

        let covering = fixes.dropFirst().reduce(fixes[0].range) { NSUnionRange($0, $1.range) }
        guard shouldChangeText(in: covering, replacementString: nil) else { return false }

        isCollapsingReminders = true
        storage.beginEditing()
        // Furthest-back first, so replacing one fix never shifts the location of another
        // that hasn't been applied yet.
        for fix in fixes.sorted(by: { $0.range.location > $1.range.location }) {
            let attributes = storage.attributes(at: fix.range.location, effectiveRange: nil)
            let text = NSAttributedString(string: fix.replacement, attributes: attributes)
            storage.replaceCharacters(in: fix.range, with: text)
        }
        storage.endEditing()
        didChangeText()
        isCollapsingReminders = false
        return true
    }

    private func setActiveTodoID(_ id: String?) {
        guard id != activeTodoID else { return }
        activeTodoID = id
        onActiveTodoChange?(id)
    }

    // Focus decides whether the caret's line shows its markers, so every way of gaining or
    // losing it has to re-derive the rendering — including the window merely stopping being
    // key, which no responder callback reports.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusObservers.forEach(NotificationCenter.default.removeObserver)
        focusObservers = []
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            let token = NotificationCenter.default.addObserver(
                forName: name, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshTokenRendering() }
            }
            focusObservers.append(token)
        }
        refreshTokenRendering()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        scheduleTokenRenderingRefresh()
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        scheduleTokenRenderingRefresh()
        return resigned
    }

    /// Deferred by one turn of the run loop: these are called *during*
    /// `makeFirstResponder(_:)`, so reading the responder here would see the state on the
    /// way in rather than the one that ends up sticking.
    private func scheduleTokenRenderingRefresh() {
        DispatchQueue.main.async { [weak self] in self?.refreshTokenRendering() }
    }

    private func tint(_ color: NSColor, local: NSRange, in paragraph: NSRange) {
        let document = NSRange(location: paragraph.location + local.location, length: local.length)
        guard let range = textRange(for: document) else { return }
        textLayoutManager?.setRenderingAttributes([.foregroundColor: color], for: range)
    }

    /// Makes sure every checklist paragraph carries exactly one id, uniformly, and that no
    /// two paragraphs share one.
    ///
    /// The explicit paths (`setKind`, `insertNewline`) mint ids themselves, but they can't
    /// cover everything. Two cases matter, and both used to silently change a line's
    /// identity — which makes sync archive the row that line owned and create a new one:
    ///
    /// - Typing at the very start of a line inherits the *previous* paragraph's typing
    ///   attributes, so the first character — the one `todoID(at:)` reads — starts
    ///   reporting the wrong id while the rest of the line still holds the right one.
    /// - Pasting a copied checklist clones ids outright.
    ///
    /// So identity is decided by which id covers the most of the paragraph, not by whatever
    /// happens to sit at character zero, and the winning id is then stamped across the whole
    /// paragraph so the ambiguity doesn't survive. Runs before the text reaches the store,
    /// and never through `didChangeText`, so it adds no undo step and can't re-enter.
    @discardableResult
    func normalizeTodoIDs() -> Bool {
        guard !isNormalizingTodoIDs, let storage = textStorage, storage.length > 0 else { return false }

        var claimed = Set<String>()
        var fixes: [(range: NSRange, id: String)] = []

        for paragraph in storage.paragraphRanges(
            intersecting: NSRange(location: 0, length: storage.length)
        ) {
            guard storage.kind(at: paragraph.location) == .todo else { continue }

            // How much of this paragraph each id actually covers.
            var coverage: [String: Int] = [:]
            storage.enumerateAttribute(.stickyTodoID, in: paragraph, options: []) { value, sub, _ in
                if let id = value as? String { coverage[id, default: 0] += sub.length }
            }

            // The best id still unclaimed by an earlier paragraph; a tie breaks
            // deterministically so this can't oscillate between runs.
            let winner = coverage
                .filter { !claimed.contains($0.key) }
                .max { ($0.value, $1.key) < ($1.value, $0.key) }?.key

            if let winner {
                claimed.insert(winner)
                // Already uniform across the whole paragraph — nothing to write.
                if coverage.count == 1, coverage[winner] == paragraph.length { continue }
                fixes.append((paragraph, winner))
            } else {
                var fresh = UUID().uuidString
                while !claimed.insert(fresh).inserted { fresh = UUID().uuidString }
                fixes.append((paragraph, fresh))
            }
        }
        guard !fixes.isEmpty else { return false }

        isNormalizingTodoIDs = true
        storage.beginEditing()
        for fix in fixes {
            storage.addAttribute(.stickyTodoID, value: fix.id, range: fix.range)
        }
        storage.endEditing()
        isNormalizingTodoIDs = false
        return true
    }

    /// The kind the *next* typed character will take, which is the only source of truth for
    /// an empty paragraph — it has no characters to carry the attribute.
    var typingKind: ParagraphKind {
        (typingAttributes[.stickyKind] as? String).flatMap(ParagraphKind.init(rawValue:)) ?? .body
    }

    private var typingIndent: Int {
        (typingAttributes[.stickyIndent] as? NSNumber)?.intValue ?? 0
    }

    var currentKind: ParagraphKind { caretParagraph().kind }

    /// Re-derive ink for text that never set an explicit colour, so changing the paper
    /// colour recolours existing text instead of leaving unreadable black on a dark note.
    ///
    /// Runs the user explicitly coloured are marked with `.stickyInkOverride` and skipped —
    /// an explicit choice must outlive a paper change.
    func reapplyInk() {
        guard let storage = textStorage, storage.length > 0 else { return }
        let full = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.enumerateAttribute(.stickyInkOverride, in: full, options: []) { value, sub, _ in
            guard (value as? NSNumber)?.boolValue != true else { return }
            storage.addAttribute(.foregroundColor, value: paper.ink.nsColor, range: sub)
        }
        storage.endEditing()
        insertionPointColor = paper.ink.nsColor
        typingAttributes[.foregroundColor] = paper.ink.nsColor
        needsDisplay = true
    }

    // MARK: - Typing behaviour

    /// Describes the paragraph the caret is sitting in, including the empty-trailing case
    /// where there are no characters to read attributes from.
    private struct CaretParagraph {
        let range: NSRange?      // nil when the paragraph has no characters yet
        let kind: ParagraphKind
        let indent: Int
        let isEmpty: Bool
        let atStart: Bool
    }

    private func caretParagraph() -> CaretParagraph {
        guard let storage = textStorage else {
            return CaretParagraph(range: nil, kind: .body, indent: 0, isEmpty: true, atStart: true)
        }
        let selection = selectedRange()
        let ns = storage.string as NSString

        // Caret past the last character: the current paragraph is the empty one after a
        // trailing newline, so its style lives in the typing attributes.
        if storage.length == 0 || selection.location >= storage.length {
            let trailingNewline = storage.length > 0 && ns.character(at: storage.length - 1) == 10
            if storage.length == 0 || trailingNewline {
                return CaretParagraph(range: nil, kind: typingKind, indent: typingIndent,
                                      isEmpty: true, atStart: true)
            }
        }

        let probe = min(selection.location, storage.length - 1)
        let paragraph = ns.paragraphRange(for: NSRange(location: probe, length: 0))
        let hasNewline = ns.character(at: paragraph.location + paragraph.length - 1) == 10
        let contentLength = paragraph.length - (hasNewline ? 1 : 0)
        return CaretParagraph(
            range: paragraph,
            kind: storage.kind(at: paragraph.location),
            indent: storage.indent(at: paragraph.location),
            isEmpty: contentLength == 0,
            atStart: selection.location == paragraph.location)
    }

    /// Return continues a list; Return on an *empty* list item leaves it.
    ///
    /// That second behaviour is the only intuitive way out of a checklist, and its absence
    /// is what made lists feel like a trap.
    override func insertNewline(_ sender: Any?) {
        let paragraph = caretParagraph()

        if paragraph.kind.isList, paragraph.isEmpty, selectedRange().length == 0 {
            if paragraph.indent > 0 {
                changeIndent(by: -1)          // outdent one level before leaving entirely
            } else {
                setKind(paragraph.kind)       // toggles back to body
            }
            return
        }

        super.insertNewline(sender)

        // Headings don't continue as headings; a continuation is never already done.
        let continuation: ParagraphKind = paragraph.kind == .h1 ? .body : paragraph.kind
        var attributes = continuation.attributes(
            indent: continuation.isList ? paragraph.indent : 0,
            ink: paper.ink.nsColor)
        if continuation == .todo { attributes[.stickyTodoID] = UUID().uuidString }
        typingAttributes = attributes

        if let storage = textStorage, selectedRange().location < storage.length {
            let ns = storage.string as NSString
            let newParagraph = ns.paragraphRange(
                for: NSRange(location: selectedRange().location, length: 0))
            storage.beginEditing()
            storage.removeAttribute(.stickyChecked, range: newParagraph)
            storage.removeAttribute(.strikethroughStyle, range: newParagraph)
            // Return pressed *mid-line* leaves the trailing half carrying the original
            // paragraph's id. Clearing it before re-adding is what stops one Notion row
            // being claimed by two paragraphs.
            storage.removeAttribute(.stickyTodoID, range: newParagraph)
            storage.addAttributes(attributes, range: newParagraph)
            storage.endEditing()
        }
        recomputeMarkers()
        needsDisplay = true
    }

    /// Backspace at the head of a list item unwinds the list rather than eating the
    /// previous line — outdent, then demote to body, then normal deletion.
    override func deleteBackward(_ sender: Any?) {
        let paragraph = caretParagraph()
        if selectedRange().length == 0, paragraph.atStart || paragraph.isEmpty,
           paragraph.kind != .body {
            if paragraph.indent > 0 {
                changeIndent(by: -1)
                return
            }
            if paragraph.isEmpty || paragraph.atStart {
                setKind(paragraph.kind)
                return
            }
        }
        super.deleteBackward(sender)
        recomputeMarkers()
        needsDisplay = true
    }

    override func insertTab(_ sender: Any?) {
        if caretParagraph().kind.isList {
            changeIndent(by: 1)
            return
        }
        super.insertTab(sender)
    }

    override func insertBacktab(_ sender: Any?) {
        if caretParagraph().kind.isList {
            changeIndent(by: -1)
            return
        }
        super.insertBacktab(sender)
    }

    func changeIndent(by delta: Int) {
        guard let storage = textStorage else { return }
        let paragraph = caretParagraph()

        guard let range = paragraph.range else {
            // Empty paragraph — only the typing attributes exist to change.
            let level = max(0, min(ParagraphKind.maxIndent, paragraph.indent + delta))
            let kind = level == 0 && delta < 0 && paragraph.indent == 0 ? ParagraphKind.body : paragraph.kind
            typingAttributes = kind.attributes(indent: level, ink: paper.ink.nsColor)
            return
        }

        let paragraphs = storage.paragraphRanges(intersecting: selectedRange())
        guard shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        for para in paragraphs {
            let kind = storage.kind(at: para.location)
            let level = max(0, min(ParagraphKind.maxIndent, storage.indent(at: para.location) + delta))
            storage.addAttributes(kind.attributes(indent: level, ink: paper.ink.nsColor), range: para)
            if level == 0 {
                storage.removeAttribute(.stickyIndent, range: para)
            }
        }
        storage.endEditing()
        didChangeText()
        recomputeMarkers()
        needsDisplay = true
    }

    // MARK: - Copy and paste

    /// The note's own archived representation, carried alongside the usual RTF.
    ///
    /// RTF has no way to express this app's custom paragraph attributes, so copying a
    /// checklist item and pasting it gave back plain body text — checkbox, tick and indent
    /// all gone. An archived `NSAttributedString` under a private type keeps them, while
    /// other apps still receive the RTF and plain text they expect.
    static let stickyPasteboardType = NSPasteboard.PasteboardType("com.vidhaan.stickynotes.sticky")

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [Self.stickyPasteboardType] + super.writablePasteboardTypes
    }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == Self.stickyPasteboardType else {
            return super.writeSelection(to: pboard, type: type)
        }
        guard let storage = textStorage, selectedRange().length > 0,
              let data = try? NSKeyedArchiver.archivedData(
                withRootObject: storage.attributedSubstring(from: selectedRange()),
                requiringSecureCoding: true)
        else { return false }
        pboard.setData(data, forType: Self.stickyPasteboardType)
        return true
    }

    /// Listed first so a paste between notes prefers it over the lossy RTF.
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [Self.stickyPasteboardType] + super.readablePasteboardTypes
    }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == Self.stickyPasteboardType else {
            return super.readSelection(from: pboard, type: type)
        }
        guard let data = pboard.data(forType: Self.stickyPasteboardType),
              let pasted = try? NSKeyedUnarchiver.unarchivedObject(
                ofClasses: NoteStore.allowedTextClasses, from: data) as? NSAttributedString,
              let storage = textStorage
        else {
            // Returning false here would drop the paste entirely — `NSTextView` doesn't try
            // the next type on its own once it has been handed one. Fall back to whatever
            // standard representation is on the pasteboard, so an unreadable payload costs
            // the custom attributes rather than the paste.
            guard let fallback = pboard.availableType(from: super.readablePasteboardTypes) else {
                return false
            }
            return super.readSelection(from: pboard, type: fallback)
        }

        // A pasted item is a new item. Identity belongs to the paragraph an id was minted
        // in, so carrying one across would hand the copy the original's Notion row and
        // archive the original. Stripped before insertion, so the delegate is notified
        // once, with the text that will actually be kept.
        let incoming = NSMutableAttributedString(attributedString: pasted)
        incoming.removeAttribute(.stickyTodoID, range: NSRange(location: 0, length: incoming.length))

        let target = rangeForUserTextChange
        guard target.location != NSNotFound,
              shouldChangeText(in: target, replacementString: incoming.string)
        else { return false }

        storage.replaceCharacters(in: target, with: incoming)
        didChangeText()
        return true
    }

    /// Markdown-style prefixes convert on the space that completes them.
    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        guard let typed = string as? String, typed == " " else { return }
        applyMarkdownPrefix()
    }

    private func applyMarkdownPrefix() {
        guard let storage = textStorage, storage.length > 0 else { return }
        let selection = selectedRange()
        guard selection.length == 0, selection.location > 0 else { return }
        let ns = storage.string as NSString
        let probe = min(selection.location, storage.length - 1)
        let paragraph = ns.paragraphRange(for: NSRange(location: probe, length: 0))
        guard selection.location > paragraph.location else { return }

        let prefixRange = NSRange(location: paragraph.location,
                                  length: selection.location - paragraph.location)
        guard let match = MarkdownShortcuts.match(ns.substring(with: prefixRange)) else { return }
        guard shouldChangeText(in: prefixRange, replacementString: "") else { return }

        storage.beginEditing()
        storage.replaceCharacters(in: prefixRange, with: "")
        storage.endEditing()
        setSelectedRange(NSRange(location: paragraph.location, length: 0))
        didChangeText()
        setKind(match.kind, toggle: false, checked: match.checked)
    }

    /// Formatting shortcuts. An `LSUIElement` app has no main menu bar, so there is nowhere
    /// else for these to live — the text view has to claim them itself.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // Cut/copy/paste/select-all/undo normally arrive from the Edit menu, which this app
        // has never had — so ⌘C, ⌘V and even the ⌘Z the README promises did nothing at all.
        // Claimed here for the same reason the formatting shortcuts are.
        if window?.firstResponder === self {
            switch (flags, key) {
            case ([.command], "x"):
                return NSApp.sendAction(#selector(NSText.cut(_:)), to: self, from: nil)
            case ([.command], "c"):
                return NSApp.sendAction(#selector(NSText.copy(_:)), to: self, from: nil)
            case ([.command], "v"):
                return NSApp.sendAction(#selector(NSText.paste(_:)), to: self, from: nil)
            case ([.command], "a"):
                return NSApp.sendAction(#selector(NSText.selectAll(_:)), to: self, from: nil)
            case ([.command], "z"):
                undoManager?.undo(); return true
            case ([.command, .shift], "z"):
                undoManager?.redo(); return true
            default: break
            }
        }

        switch (flags, key) {
        case ([.command], "b"): toggleTrait(.boldFontMask); return true
        case ([.command], "i"): toggleTrait(.italicFontMask); return true
        case ([.command], "u"): toggleLineAttribute(.underlineStyle); return true
        case ([.command, .shift], "l"): setKind(.todo); return true
        case ([.command, .shift], "8"): setKind(.bullet); return true
        case ([.command, .shift], "x"): toggleLineAttribute(.strikethroughStyle); return true
        case ([.command], "k"): addLinkToSelection(); return true
        case ([.command, .option], "1"): setKind(.h1); return true
        case ([.command, .option], "0"): setKind(.body, toggle: false); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    /// Links the selection, or unlinks it if it's already a link.
    func addLinkToSelection() {
        guard let storage = textStorage else { return }
        let range = selectedRange()
        guard range.length > 0 else { return }

        if storage.attribute(.link, at: range.location, effectiveRange: nil) != nil {
            guard shouldChangeText(in: range, replacementString: nil) else { return }
            storage.beginEditing()
            storage.removeAttribute(.link, range: range)
            storage.removeAttribute(.underlineStyle, range: range)
            storage.endEditing()
            didChangeText()
            return
        }

        let selected = (storage.string as NSString).substring(with: range)
        let alert = NSAlert()
        alert.messageText = "Add Link"
        alert.informativeText = "Where should “\(selected.prefix(40))” point?"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "example.com"
        if selected.contains(".") { field.stringValue = selected }
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text) else { return }

        guard shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        storage.addAttribute(.link, value: url, range: range)
        storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        storage.endEditing()
        didChangeText()
    }

    // MARK: - Selection geometry

    /// Screen rect enclosing the current selection, for positioning the floating toolbar.
    ///
    /// TextKit 2 has no "selection rect" property, but `enumerateTextSegments` walks the
    /// per-line segments a selection covers; their union is what we want.
    func selectionRectOnScreen() -> NSRect? {
        guard let layoutManager = textLayoutManager,
              let contentManager = layoutManager.textContentManager,
              let window else { return nil }
        let selection = selectedRange()
        guard selection.length > 0 else { return nil }

        guard let start = contentManager.location(
                contentManager.documentRange.location, offsetBy: selection.location),
              let end = contentManager.location(start, offsetBy: selection.length),
              let range = NSTextRange(location: start, end: end)
        else { return nil }

        var union: NSRect?
        layoutManager.enumerateTextSegments(in: range, type: .selection, options: []) {
            _, rect, _, _ in
            union = union.map { $0.union(rect) } ?? rect
            return true
        }
        guard var rect = union, rect.width > 0 || rect.height > 0 else { return nil }

        rect.origin.x += textContainerInset.width
        rect.origin.y += textContainerInset.height
        // Clip to what's actually visible, so a toolbar never points at a scrolled-away line.
        guard rect.intersects(visibleRect) else { return nil }
        return window.convertToScreen(convert(rect, to: nil))
    }

    // MARK: - Character formatting

    /// Menu actions apply to the selection when there is one, and to the whole note
    /// otherwise — on a sticky note "change the font" almost always means all of it.
    private var formattingRange: NSRange {
        let selection = selectedRange()
        guard selection.length == 0 else { return selection }
        return NSRange(location: 0, length: textStorage?.length ?? 0)
    }

    func applyFontFamily(_ family: String) {
        mutateFonts { Typography.reFamily($0, to: family) }
    }

    func applyFontSize(_ size: CGFloat) {
        mutateFonts { NSFontManager.shared.convert($0, toSize: size) }
    }

    private func mutateFonts(_ transform: (NSFont) -> NSFont) {
        guard let storage = textStorage, storage.length > 0 else { return }
        let range = formattingRange
        guard range.length > 0, shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        storage.enumerateAttribute(.font, in: range, options: []) { value, sub, _ in
            storage.addAttribute(.font, value: transform((value as? NSFont) ?? Typography.body), range: sub)
        }
        storage.endEditing()
        didChangeText()
        if let current = typingAttributes[.font] as? NSFont {
            typingAttributes[.font] = transform(current)
        }
        recomputeMarkers()
        needsDisplay = true
    }

    func applyTextColor(_ color: NSColor) {
        guard let storage = textStorage, storage.length > 0 else { return }
        let range = formattingRange
        guard range.length > 0, shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        storage.addAttribute(.foregroundColor, value: color, range: range)
        storage.addAttribute(.stickyInkOverride, value: NSNumber(value: true), range: range)
        storage.endEditing()
        didChangeText()
        typingAttributes[.foregroundColor] = color
        needsDisplay = true
    }

    /// Clears an explicit colour so the text follows the paper again.
    func resetTextColor() {
        guard let storage = textStorage, storage.length > 0 else { return }
        let range = formattingRange
        guard range.length > 0, shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        storage.removeAttribute(.stickyInkOverride, range: range)
        storage.addAttribute(.foregroundColor, value: paper.ink.nsColor, range: range)
        storage.endEditing()
        didChangeText()
        typingAttributes[.foregroundColor] = paper.ink.nsColor
        needsDisplay = true
    }

    func toggleTrait(_ trait: NSFontTraitMask) {
        Typography.toggleTrait(trait, in: self)
        needsDisplay = true
    }

    /// Flips a whole-number attribute (underline, strikethrough) across the range.
    func toggleLineAttribute(_ key: NSAttributedString.Key) {
        guard let storage = textStorage, storage.length > 0 else { return }
        let range = formattingRange
        guard range.length > 0, shouldChangeText(in: range, replacementString: nil) else { return }
        let isOn = storage.attribute(key, at: range.location, effectiveRange: nil) != nil
        storage.beginEditing()
        if isOn {
            storage.removeAttribute(key, range: range)
        } else {
            storage.addAttribute(key, value: NSUnderlineStyle.single.rawValue, range: range)
        }
        storage.endEditing()
        didChangeText()
        needsDisplay = true
    }
}
