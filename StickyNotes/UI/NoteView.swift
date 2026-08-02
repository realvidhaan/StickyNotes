import AppKit
import SwiftUI

/// Holds a reference to the editor without being SwiftUI state.
///
/// The text view is created during `makeNSView`, i.e. mid-layout. Writing that into
/// `@State` would mutate state during a view update; a plain reference box sidesteps it,
/// and the menu reads it lazily when opened.
final class TextViewBox {
    weak var view: StickyTextView?
}

/// The contents of one note panel: paper, chrome, and the editor.
struct NoteView: View {
    let note: Note
    let initialText: NSAttributedString?
    var onTextChange: (NSAttributedString) -> Void
    var onAppearanceChange: (NoteAppearance) -> Void
    var onSizeChange: (CGSize) -> Void
    var onFloatingChange: (Bool) -> Void
    var onAllSpacesChange: (Bool) -> Void
    var onExcludedFromSyncChange: (Bool) -> Void
    var onHide: () -> Void
    var onDelete: () -> Void
    var onTextViewReady: (StickyTextView) -> Void

    @State private var isHovering = false
    @State private var box = TextViewBox()

    /// Transparent margin so the paper's glow and shadow aren't clipped by the window frame.
    static let shadowPadding: CGFloat = 18
    static let curl = CurlGeometry()
    static let textSidePadding: CGFloat = 10

    var body: some View {
        ZStack(alignment: .top) {
            NotePaper(appearance: note.appearance, geometry: NoteView.curl)
                .padding(NoteView.shadowPadding)

            VStack(spacing: 0) {
                // Quiet but never invisible. Fully hiding the chrome makes the note prettier
                // and makes the ⋯ menu — the only complete formatting surface — impossible
                // to discover.
                header
                    .opacity(isHovering ? 1 : 0.4)
                    .animation(.easeOut(duration: 0.16), value: isHovering)

                StickyTextViewRep(
                    noteID: note.id,
                    initialText: initialText,
                    appearance: note.appearance,
                    onChange: onTextChange,
                    onTextViewReady: { view in
                        box.view = view
                        onTextViewReady(view)
                    }
                )
                .padding(.horizontal, NoteView.textSidePadding)
                // Clears the peeled corner. `NSTextContainer.exclusionPaths` can't express
                // this: exclusions live in document coordinates, but the curl sits at a
                // fixed spot in the *viewport*, so a long note would scroll text straight
                // through it. Reserving the band is the honest fix.
                .padding(.bottom, NoteView.curl.textBottomInset(
                    textLeftInset: NoteView.textSidePadding + StickyTextViewRep.textInset))
            }
            .padding(NoteView.shadowPadding)
        }
        .onHover { isHovering = $0 }
    }

    private var header: some View {
        HStack(spacing: 2) {
            // Both of these are NSViewRepresentables, which report no intrinsic size —
            // without explicit frames SwiftUI lets them expand and the row's contents end
            // up centred in a stretched header instead of sitting at the top-left.
            NoteMenu(
                appearance: note.appearance,
                textView: { box.view },
                onAppearanceChange: onAppearanceChange,
                onSizeChange: onSizeChange,
                isFloating: note.isFloating,
                onFloatingChange: onFloatingChange,
                allSpaces: note.showsOnAllSpaces,
                onAllSpacesChange: onAllSpacesChange,
                excludedFromSync: note.excludedFromNotionSync,
                onExcludedFromSyncChange: onExcludedFromSyncChange,
                onDelete: onDelete)
            .frame(width: 26, height: 18)

            // Everything between the buttons drags the window.
            WindowDragHandle {
                Color.clear.contentShape(Rectangle())
            }
            .frame(maxWidth: .infinity)
            .frame(height: 18)

            // Hides rather than deletes. A close button that destroys data with no
            // confirmation and no undo is a trap; "Delete Note" lives in the menu.
            Button(action: onHide) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(note.appearance.chrome.color.opacity(0.75))
                    .frame(width: 18, height: 18)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Hide note (find it again in the menu bar)")
        }
        .padding(.horizontal, 8)
        .padding(.top, 7)
    }
}

/// Drags the window natively via `performDrag(with:)`.
///
/// Native dragging gives edge snapping and Spaces behaviour for free, and never fights the
/// text view for the mouse the way a SwiftUI `DragGesture` would.
struct WindowDragHandle<Content: View>: NSViewRepresentable {
    @ViewBuilder var content: () -> Content

    func makeNSView(context: Context) -> NSView {
        let host = DragView()
        let hosted = NSHostingView(rootView: content())
        hosted.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(hosted)
        NSLayoutConstraint.activate([
            hosted.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            hosted.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            hosted.topAnchor.constraint(equalTo: host.topAnchor),
            hosted.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        return host
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}
