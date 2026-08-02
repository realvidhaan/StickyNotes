import CoreGraphics
import Foundation

/// Metadata for a single sticky note.
///
/// The note's *text* is not stored here — it lives beside this record as an archived
/// `NSAttributedString` (see `StoreLocation`). Keeping the JSON free of text blobs keeps
/// it cheap to parse, which matters if a read-only widget ever reads these files.
struct Note: Codable, Identifiable, Equatable {
    var id: UUID
    var schemaVersion: Int
    /// Screen coordinates, AppKit convention (origin bottom-left of the primary display).
    var frame: CGRect
    /// Which display the note was last on, so it can be restored there.
    var displayUUID: String?
    var appearance: NoteAppearance
    /// When true the note floats above other app windows rather than behaving like a document.
    var isFloating: Bool
    /// Hidden notes stay in the store and the menu-bar list, but their window is closed.
    var isHidden: Bool
    /// Follows you between Spaces instead of staying on the one it was made on.
    var showsOnAllSpaces: Bool
    /// First line of the note's text, kept here so the menu-bar list doesn't have to
    /// unarchive every note's rich text just to draw a label.
    var title: String
    /// Keeps this note's checklist items out of Notion entirely — for scratch notes that
    /// would only clutter a task list.
    var excludedFromNotionSync: Bool
    var createdAt: Date
    var modifiedAt: Date

    /// macOS desktop-widget grid, measured off a real desktop: a 155 pt unit with a 17 pt
    /// gutter. Matching it is what makes a note sit correctly beside real widgets instead
    /// of looking arbitrarily narrow.
    static let gridUnit: CGFloat = 155
    static let gridGutter: CGFloat = 17

    static func gridSize(columns: Int, rows: Int) -> CGSize {
        CGSize(
            width: gridUnit * CGFloat(columns) + gridGutter * CGFloat(columns - 1),
            height: gridUnit * CGFloat(rows) + gridGutter * CGFloat(rows - 1))
    }

    /// 2×2 — square, as wide as a medium widget. The most useful default for a note.
    static let defaultSize = Note.gridSize(columns: 2, rows: 2)
    static let minSize = CGSize(width: gridUnit, height: 120)

    enum SizePreset: String, CaseIterable, Identifiable {
        case small, wide, medium, large

        var id: String { rawValue }

        var columns: Int {
            switch self {
            case .small: 1
            case .wide, .medium, .large: 2
            }
        }

        var rows: Int {
            switch self {
            case .small, .wide: 1
            case .medium: 2
            case .large: 3
            }
        }

        var title: String { "\(label)  (\(columns)×\(rows))" }

        private var label: String {
            switch self {
            case .small: "Small"
            case .wide: "Wide"
            case .medium: "Medium"
            case .large: "Large"
            }
        }

        var size: CGSize { Note.gridSize(columns: columns, rows: rows) }
    }

    init(
        id: UUID = UUID(),
        frame: CGRect,
        displayUUID: String? = nil,
        appearance: NoteAppearance = .pink,
        isFloating: Bool = false,
        isHidden: Bool = false,
        showsOnAllSpaces: Bool = false,
        title: String = "",
        excludedFromNotionSync: Bool = false,
        createdAt: Date = Date(),
        modifiedAt: Date = Date()
    ) {
        self.id = id
        self.schemaVersion = Note.currentSchemaVersion
        self.frame = frame
        self.displayUUID = displayUUID
        self.appearance = appearance
        self.isFloating = isFloating
        self.isHidden = isHidden
        self.showsOnAllSpaces = showsOnAllSpaces
        self.title = title
        self.excludedFromNotionSync = excludedFromNotionSync
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
    }

    static let currentSchemaVersion = 1

    /// Decode defensively: a note written by a newer build must not become unreadable,
    /// and a missing field must not throw away the whole note.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        frame = try c.decodeIfPresent(CGRect.self, forKey: .frame)
            ?? CGRect(origin: .zero, size: Note.defaultSize)
        displayUUID = try c.decodeIfPresent(String.self, forKey: .displayUUID)
        appearance = try c.decodeIfPresent(NoteAppearance.self, forKey: .appearance) ?? .pink
        isFloating = try c.decodeIfPresent(Bool.self, forKey: .isFloating) ?? false
        isHidden = try c.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
        showsOnAllSpaces = try c.decodeIfPresent(Bool.self, forKey: .showsOnAllSpaces) ?? false
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        excludedFromNotionSync = try c.decodeIfPresent(Bool.self, forKey: .excludedFromNotionSync) ?? false
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        modifiedAt = try c.decodeIfPresent(Date.self, forKey: .modifiedAt) ?? createdAt
    }
}
