import SwiftUI

/// The paper: frosted translucent body, a faint rim glow, and a softly lifted corner.
///
/// Layer order matters and is not arbitrary:
/// 1. the paper tint, kept below full opacity so the window's blur shows through
/// 2. a specular rim that reads as the thickness of a glass edge
/// 3. the flap's cast shadow, **clipped to the body** so it falls on paper and never floats
///    in the empty bite
/// 4. the flap itself, brightest at the crease
///
/// The translucency itself comes from `PaperBackdropView` behind this view — see the note
/// there about why it cannot live in this `ZStack`.
struct NotePaper: View {
    let appearance: NoteAppearance
    var geometry = CurlGeometry()

    /// How opaque the tint is over the blur. Low enough that the wallpaper reads through,
    /// high enough that the note keeps its colour rather than turning into grey frosting.
    private static let tintOpacity: Double = 0.64

    var body: some View {
        let shape = NoteBodyShape(geometry: geometry)

        ZStack {
            // A faint outer glow so the note separates from the desktop without a hard edge.
            shape
                .stroke(Color.white.opacity(0.42), lineWidth: 1.5)
                .blur(radius: 3.5)

            shape
                .fill(
                    LinearGradient(
                        colors: [
                            appearance.paperTop.color.opacity(Self.tintOpacity - 0.05),
                            appearance.paperBottom.color.opacity(Self.tintOpacity + 0.05),
                        ],
                        startPoint: .top,
                        endPoint: .bottom)
                )
                // Much softer than a real paper drop shadow — a glass pane rests, it doesn't loom.
                .shadow(color: .black.opacity(0.16), radius: 9, x: 0, y: 4)

            // Glass rim: bright along the top where light catches the edge, fading down.
            shape
                .stroke(
                    LinearGradient(
                        colors: [
                            .white.opacity(0.70),
                            .white.opacity(0.18),
                            .white.opacity(0.32),
                        ],
                        startPoint: .top,
                        endPoint: .bottom),
                    lineWidth: 1)
                .blendMode(.plusLighter)
                .opacity(0.7)

            // The tip is lifted highest so its shadow is displaced most; the crease is flush
            // so displacement there is zero. Offsetting along the fold normal into the note
            // keeps the shadow on paper rather than in the bite.
            CurlFlapShape(geometry: geometry)
                .fill(Color.black.opacity(0.09))
                .blur(radius: 7)
                .offset(x: 3.5, y: -3.5)
                .clipShape(shape)

            CurlFlapShape(geometry: geometry)
                .fill(flapGradient)
                .overlay(
                    CurlFlapShape(geometry: geometry)
                        .stroke(appearance.paperBottom.darkened(0.06).color.opacity(0.26),
                                lineWidth: 0.5)
                )

            CreaseShape(geometry: geometry)
                .stroke(appearance.paperBottom.darkened(0.12).color.opacity(0.18), lineWidth: 0.5)
        }
        .compositingGroup()
    }

    /// Brightest at the fold, darkest at the free tip.
    ///
    /// This is the opposite of the intuitive guess. Under light-from-above the surface
    /// nearest the crease tilts toward the viewer and the light; the tip tilts away and
    /// self-occludes. `.bottomLeading -> .topTrailing` runs perpendicular to the fold.
    ///
    /// The range is deliberately narrow. A wide light-to-dark sweep reads as a hard plastic
    /// fold; paper turning over itself barely changes value.
    private var flapGradient: LinearGradient {
        LinearGradient(
            colors: [
                appearance.paperTop.lightened(0.09).color.opacity(0.92),
                appearance.paperBottom.darkened(0.01).color.opacity(0.88),
            ],
            startPoint: .bottomLeading,
            endPoint: .topTrailing)
    }
}
