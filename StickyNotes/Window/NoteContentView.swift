import AppKit
import SwiftUI

/// The behind-window blur, masked to the note's silhouette.
///
/// This lives *behind* the SwiftUI hosting view rather than inside it. An
/// `NSViewRepresentable` placed in a `ZStack` becomes a real AppKit subview and composites
/// above SwiftUI-drawn content no matter what order the `ZStack` declares — which paints
/// over the tint, the text and the curl.
final class PaperBackdropView: NSVisualEffectView {
    /// Silhouette to clip the blur to, in this view's coordinates (top-left origin).
    var pathProvider: ((CGSize) -> Path)?

    private var maskedSize: CGSize = .zero

    override func layout() {
        super.layout()
        rebuildMaskIfNeeded()
    }

    func rebuildMask() {
        maskedSize = .zero
        rebuildMaskIfNeeded()
    }

    private func rebuildMaskIfNeeded() {
        guard let pathProvider else { return }
        let size = bounds.size
        guard size.width > 1, size.height > 1, size != maskedSize else { return }
        maskedSize = size

        // The curl and corner radius are absolute sizes, so a stretchable mask would
        // distort them — regenerate on every resize instead.
        maskImage = NSImage(size: size, flipped: true) { rect in
            NSColor.black.setFill()
            NSBezierPath(cgPath: pathProvider(rect.size).cgPath).fill()
            return true
        }
    }
}

/// Hosts the backdrop and the SwiftUI content, and makes everything outside the paper
/// click-through.
///
/// Without this, the transparent margin reserved for the note's shadow — and the bite taken
/// out of the peeled corner — would silently swallow clicks meant for whatever is behind.
final class NoteContentView: NSView {
    var interactiveShape: ((CGSize) -> Path)?

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let interactiveShape else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        guard interactiveShape(bounds.size).contains(local) else { return nil }
        return super.hitTest(point)
    }
}
