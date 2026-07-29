import AppKit

/// Display bookkeeping, so notes come back where you left them — and stay reachable when
/// the display they were on is gone.
enum Screens {
    static func uuid(for screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        let displayID = CGDirectDisplayID(number.uint32Value)
        guard let cfUUID = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else {
            return nil
        }
        return CFUUIDCreateString(nil, cfUUID) as String
    }

    static func uuid(containing point: CGPoint) -> String? {
        screen(containing: point).flatMap(uuid(for:))
    }

    static func screen(containing point: CGPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
    }

    static func screen(withUUID uuid: String) -> NSScreen? {
        NSScreen.screens.first { Screens.uuid(for: $0) == uuid }
    }

    /// Force a frame to be visible somewhere.
    ///
    /// Without this, undocking a laptop leaves every note parked at coordinates on a display
    /// that no longer exists — invisible, with hand-editing JSON as the only recovery.
    static func clampToVisible(_ frame: CGRect, preferring uuid: String?) -> CGRect {
        let target = uuid.flatMap(screen(withUUID:))
            ?? NSScreen.screens.first { $0.frame.intersects(frame) }
            ?? NSScreen.main

        guard let visible = target?.visibleFrame else { return frame }

        var result = frame
        result.size.width = min(result.width, visible.width)
        result.size.height = min(result.height, visible.height)
        result.origin.x = min(max(result.minX, visible.minX), visible.maxX - result.width)
        result.origin.y = min(max(result.minY, visible.minY), visible.maxY - result.height)
        return result
    }

    /// Where a brand-new note should appear: near the top-left of the active screen,
    /// stepped down and right for each note already there so they never stack invisibly.
    static func cascadeOrigin(existing count: Int, size: CGSize) -> CGPoint {
        let visible = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let step: CGFloat = 26
        let wrap = 8
        let column = CGFloat(count / wrap)
        let row = CGFloat(count % wrap)
        return CGPoint(
            x: visible.minX + 40 + column * (size.width + 20) + row * step,
            y: visible.maxY - size.height - 40 - row * step
        )
    }
}
