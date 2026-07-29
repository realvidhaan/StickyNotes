import CoreGraphics
import SwiftUI

/// Shared maths for the peeled bottom-left corner: the fold line, and the lifted flap.
///
/// Coordinates are SwiftUI's (origin top-left, y growing downward), so the note's
/// bottom-left corner is `(minX, maxY)`.
///
/// Two things this deliberately does *not* do, both of which look wrong:
///
/// * **The fold line is straight, not an S-curve.** A curve tangent to the bottom edge at
///   `A` and to the left edge at `B` is, by definition, a rounded corner — it bulges toward
///   the corner rather than into the note. A real peel's crease is a near-straight diagonal;
///   the flap and its cast shadow are what stop it reading as a chamfer.
/// * **The flap does not straddle the fold.** Mirroring the corner across the chord gives
///   the right target point, but a shape symmetric about the chord puts half the flap over
///   the empty bite, which reads as "there is still paper down there" and kills the peel.
///   Every control point below sits strictly on the note's side of the fold.
struct CurlGeometry: Equatable {
    /// Size of the peel along each edge, in points. Deliberately a constant rather than a
    /// fraction of the note: a real peel is a physical size, and scaling it with the note
    /// makes big notes look like origami.
    var curl: CGFloat = 46
    var cornerRadius: CGFloat = 10
    /// How far the corner is peeled back: 0.55 is shy, 0.80 aggressive.
    var peel: CGFloat = 0.80
    /// Bow of the crease, in units of `curl`, measured along the fold's normal.
    /// Positive bows into the note (a deeper bite in the middle, as on a real peel);
    /// 0 is a dead-straight diagonal.
    var bow: CGFloat = 0.20

    /// Vertical space to reserve under the text so it never runs into the peel.
    ///
    /// The crease runs `x + h = curl`, so text whose left edge already sits `textLeftInset`
    /// from the note's edge only needs to clear the remainder — plus the bow, which for a
    /// quadratic peaks at half its control offset.
    func textBottomInset(textLeftInset: CGFloat, margin: CGFloat = 6) -> CGFloat {
        let bowDepth = bow * curl * 0.7071 / 2
        return max(0, curl - textLeftInset + bowDepth + margin)
    }

    /// Resolved curl size for a given note, honouring both constraints:
    /// `curl >= 2 * cornerRadius` (otherwise you get a rounded corner *and* a fold, which
    /// reads as a rendering bug) and `curl <= 0.35 * min(width, height)`.
    func resolvedCurl(in rect: CGRect) -> CGFloat {
        let upper = 0.35 * min(rect.width, rect.height)
        return max(2 * cornerRadius, min(curl, upper))
    }

    func resolvedRadius(in rect: CGRect) -> CGFloat {
        min(cornerRadius, resolvedCurl(in: rect) / 2)
    }

    /// Where the fold meets the bottom edge.
    func foldStart(in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX + resolvedCurl(in: rect), y: rect.maxY)
    }

    /// Where the fold meets the left edge.
    func foldEnd(in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX, y: rect.maxY - resolvedCurl(in: rect))
    }

    /// The free tip of the lifted flap — the corner point reflected across the fold, pulled
    /// back toward the fold by `peel` to foreshorten it.
    func flapTip(in rect: CGRect) -> CGPoint {
        let c = resolvedCurl(in: rect)
        let mid = CGPoint(x: rect.minX + c / 2, y: rect.maxY - c / 2)
        // Reflecting (minX, maxY) across the chord gives (minX + c, maxY - c).
        let reflected = CGPoint(x: rect.minX + c, y: rect.maxY - c)
        return CGPoint(
            x: mid.x + peel * (reflected.x - mid.x),
            y: mid.y + peel * (reflected.y - mid.y))
    }

    /// Control point for the crease. Shared by the body and the flap so the two edges are
    /// exactly coincident — any mismatch shows as a bright or dark seam.
    func creaseControl(in rect: CGRect) -> CGPoint {
        let c = resolvedCurl(in: rect)
        let mid = CGPoint(x: rect.minX + c / 2, y: rect.maxY - c / 2)
        let unit = bow * c * 0.7071   // fold normal, pointing into the note
        return CGPoint(x: mid.x + unit, y: mid.y - unit)
    }

    /// The lifted flap: tapering to points at both ends of the fold, widest in the middle,
    /// exactly as a real lifted corner does.
    func flapPath(in rect: CGRect) -> Path {
        let c = resolvedCurl(in: rect)
        let a = foldStart(in: rect)
        let b = foldEnd(in: rect)
        let tip = flapTip(in: rect)
        func p(_ dx: CGFloat, _ dy: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + dx * c, y: rect.maxY - dy * c)
        }

        var path = Path()
        path.move(to: a)
        path.addCurve(to: tip, control1: p(1.02, 0.30), control2: p(1.00, 0.66))
        path.addCurve(to: b, control1: p(0.66, 1.00), control2: p(0.30, 1.02))
        path.addQuadCurve(to: a, control: creaseControl(in: rect))   // back along the crease
        path.closeSubpath()
        return path
    }

    /// The note's silhouette: a rounded rectangle whose bottom-left corner has been
    /// replaced by the fold, so the bite is a genuine hole in the paper.
    func bodyPath(in rect: CGRect) -> Path {
        let r = resolvedRadius(in: rect)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
                    tangent2End: CGPoint(x: rect.maxX, y: rect.minY + r), radius: r)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
                    tangent2End: CGPoint(x: rect.maxX - r, y: rect.maxY), radius: r)
        path.addLine(to: foldStart(in: rect))
        path.addQuadCurve(to: foldEnd(in: rect), control: creaseControl(in: rect))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                    tangent2End: CGPoint(x: rect.minX + r, y: rect.minY), radius: r)
        path.closeSubpath()
        return path
    }

    /// Just the crease, for the hairline that actually sells the fold.
    func creasePath(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: foldStart(in: rect))
        path.addQuadCurve(to: foldEnd(in: rect), control: creaseControl(in: rect))
        return path
    }
}

struct NoteBodyShape: Shape {
    var geometry = CurlGeometry()
    func path(in rect: CGRect) -> Path { geometry.bodyPath(in: rect) }
}

struct CurlFlapShape: Shape {
    var geometry = CurlGeometry()
    func path(in rect: CGRect) -> Path { geometry.flapPath(in: rect) }
}

struct CreaseShape: Shape {
    var geometry = CurlGeometry()
    func path(in rect: CGRect) -> Path { geometry.creasePath(in: rect) }
}
