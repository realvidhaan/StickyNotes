import AppKit

/// Keeps a checklist in the order you'd sort it by hand: open items first, most urgent at
/// the top, ticked ones out of the way at the bottom.
///
/// Only ever reorders *within a contiguous run* of checklist lines. Sorting across the
/// whole note would drag items through headings and prose and shuffle unrelated lists
/// together — a run is the only unit where reordering means what the user expects.
extension StickyTextView {

    private struct TodoRun {
        let range: NSRange
        let paragraphs: [NSRange]
    }

    /// Debounced so a line doesn't leap away between two keystrokes of the `!!` being typed.
    func scheduleTodoReorder(after delay: Duration = .milliseconds(650)) {
        reorderTask?.cancel()
        reorderTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.reorderTodos()
        }
    }

    func reorderTodos() {
        guard let storage = textStorage, storage.length > 0 else { return }
        // Never yank text out from under an active selection or a half-composed character.
        guard selectedRange().length == 0, !hasMarkedText(), hiddenRunRange == nil else { return }

        // Back to front: an earlier run's rewrite would invalidate a later run's ranges.
        for run in runs(in: storage).reversed() {
            let order = desiredOrder(of: run, in: storage)
            guard order != Array(order.indices) else { continue }
            apply(order, to: run, in: storage)
            return   // one run per pass keeps the animation legible
        }
    }

    // MARK: - What order things belong in

    private func runs(in storage: NSTextStorage) -> [TodoRun] {
        var result: [TodoRun] = []
        var current: [NSRange] = []

        func close() {
            defer { current = [] }
            guard current.count > 1, let first = current.first, let last = current.last else { return }
            result.append(TodoRun(
                range: NSRange(location: first.location, length: NSMaxRange(last) - first.location),
                paragraphs: current))
        }

        for paragraph in storage.paragraphRanges(
            intersecting: NSRange(location: 0, length: storage.length)
        ) {
            if paragraph.length > 0, storage.kind(at: paragraph.location) == .todo {
                current.append(paragraph)
            } else {
                close()
            }
        }
        close()
        return result
    }

    /// Unticked before ticked, then high priority before low. Stable, so anything that ties
    /// stays exactly where it was typed — the list must not churn for no reason.
    private func desiredOrder(of run: TodoRun, in storage: NSTextStorage) -> [Int] {
        let ns = storage.string as NSString
        let keys = run.paragraphs.enumerated().map { index, paragraph -> (Int, Int, Int) in
            let done = storage.isChecked(at: paragraph.location) ? 1 : 0
            let line = TodoSyntax.parse(ns.substring(with: paragraph).trimmingCharacters(in: .newlines))
            return (done, -(line.priority?.rawValue ?? 0), index)
        }
        return keys.sorted {
            $0.0 != $1.0 ? $0.0 < $1.0
                : $0.1 != $1.1 ? $0.1 < $1.1
                : $0.2 < $1.2
        }.map(\.2)
    }

    // MARK: - Doing the move

    private func apply(_ order: [Int], to run: TodoRun, in storage: NSTextStorage) {
        let ns = storage.string as NSString
        let caret = caretAnchor(in: run, storage: storage)
        let snapshots = shouldAnimate ? captureSnapshots(of: run, in: storage) : [:]

        // Every paragraph keeps its own trailing newline except the last, which keeps
        // whatever the original run ended with — otherwise reordering would either weld two
        // lines together or grow a stray blank one.
        let endsWithNewline = ns.substring(with: run.range).hasSuffix("\n")
        let rebuilt = NSMutableAttributedString()
        for (position, index) in order.enumerated() {
            let paragraph = run.paragraphs[index]
            let piece = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: paragraph))
            if piece.string.hasSuffix("\n") {
                piece.deleteCharacters(in: NSRange(location: piece.length - 1, length: 1))
            }
            rebuilt.append(piece)

            let isLast = position == order.count - 1
            if !isLast || endsWithNewline {
                let attributes = storage.attributes(at: paragraph.location, effectiveRange: nil)
                rebuilt.append(NSAttributedString(string: "\n", attributes: attributes))
            }
        }

        guard rebuilt.length == run.range.length,
              shouldChangeText(in: run.range, replacementString: rebuilt.string)
        else { return }

        storage.beginEditing()
        storage.replaceCharacters(in: run.range, with: rebuilt)
        storage.endEditing()
        didChangeText()

        restore(caret, in: run, storage: storage)
        recomputeMarkers()

        if snapshots.isEmpty {
            refreshTokenRendering()
            needsDisplay = true
        } else {
            fly(snapshots, in: run, storage: storage)
        }
    }

    private var shouldAnimate: Bool {
        !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && window != nil
    }

    // MARK: - Caret

    /// The caret is tracked by *which item* it was in, not by offset — the whole point is
    /// that the line moves, and the caret has to move with it.
    private func caretAnchor(in run: TodoRun, storage: NSTextStorage) -> (id: String, offset: Int)? {
        let location = selectedRange().location
        guard NSLocationInRange(location, run.range) else { return nil }
        guard let paragraph = run.paragraphs.first(where: { NSLocationInRange(location, $0) }),
              let id = storage.todoID(at: paragraph.location)
        else { return nil }
        return (id, location - paragraph.location)
    }

    private func restore(_ anchor: (id: String, offset: Int)?, in run: TodoRun, storage: NSTextStorage) {
        guard let anchor else { return }
        for paragraph in storage.paragraphRanges(intersecting: run.range) {
            guard storage.todoID(at: paragraph.location) == anchor.id else { continue }
            let offset = min(anchor.offset, max(0, paragraph.length - 1))
            setSelectedRange(NSRange(location: paragraph.location + offset, length: 0))
            return
        }
    }

    // MARK: - The animation

    /// Renders each line to a bitmap *before* the text moves, so the pieces that fly are
    /// pixel-identical to what was on screen a moment ago.
    private func captureSnapshots(of run: TodoRun, in storage: NSTextStorage) -> [String: (rect: NSRect, image: NSImage)] {
        var result: [String: (rect: NSRect, image: NSImage)] = [:]
        for paragraph in run.paragraphs {
            guard let id = storage.todoID(at: paragraph.location),
                  let rect = lineStrip(for: paragraph),
                  let image = snapshot(rect)
            else { continue }
            result[id] = (rect, image)
        }
        return result
    }

    private func fly(
        _ snapshots: [String: (rect: NSRect, image: NSImage)],
        in run: TodoRun, storage: NSTextStorage
    ) {
        var destinations: [(NSImageView, NSRect)] = []
        for paragraph in storage.paragraphRanges(intersecting: run.range) {
            guard let id = storage.todoID(at: paragraph.location),
                  let snapshot = snapshots[id],
                  let destination = lineStrip(for: paragraph)
            else { continue }

            let overlay = NSImageView(frame: snapshot.rect)
            overlay.image = snapshot.image
            overlay.imageScaling = .scaleNone
            overlay.wantsLayer = true
            addSubview(overlay)
            destinations.append((overlay, destination))
        }

        guard !destinations.isEmpty else {
            refreshTokenRendering()
            needsDisplay = true
            return
        }

        // Hide the real text for the duration; the snapshots are standing in for it.
        hiddenRunRange = run.range
        hideRendering(run.range, hidden: true)
        needsDisplay = true

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.26
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            for (overlay, destination) in destinations {
                overlay.animator().frame = destination
            }
        } completionHandler: { [weak self] in
            for (overlay, _) in destinations { overlay.removeFromSuperview() }
            guard let self else { return }
            self.hiddenRunRange = nil
            self.refreshTokenRendering()
            self.needsDisplay = true
        }
    }

    private func hideRendering(_ range: NSRange, hidden: Bool) {
        guard let layoutManager = textLayoutManager, let textRange = textRange(for: range) else { return }
        guard hidden else {
            layoutManager.setRenderingAttributes([:], for: textRange)
            return
        }
        layoutManager.setRenderingAttributes([
            .foregroundColor: NSColor.clear,
            .strikethroughColor: NSColor.clear,
            .underlineColor: NSColor.clear,
        ], for: textRange)
    }

    /// The full-width band a paragraph occupies, gutter included — a checkbox has to fly
    /// along with the line it belongs to.
    private func lineStrip(for paragraph: NSRange) -> NSRect? {
        guard let layoutManager = textLayoutManager,
              let textRange = textRange(for: paragraph)
        else { return nil }

        var union: NSRect?
        layoutManager.enumerateTextSegments(in: textRange, type: .standard, options: []) {
            _, rect, _, _ in
            union = union.map { $0.union(rect) } ?? rect
            return true
        }
        guard var rect = union, rect.height > 0 else { return nil }
        rect.origin.y += textContainerInset.height
        rect.origin.x = 0
        rect.size.width = bounds.width
        return rect.insetBy(dx: 0, dy: -1)
    }

    private func snapshot(_ rect: NSRect) -> NSImage? {
        guard rect.width > 1, rect.height > 1,
              let rep = bitmapImageRepForCachingDisplay(in: rect)
        else { return nil }
        cacheDisplay(in: rect, to: rep)
        let image = NSImage(size: rect.size)
        image.addRepresentation(rep)
        return image
    }
}
