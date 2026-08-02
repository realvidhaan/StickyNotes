# Sticky Notes

Aesthetic sticky notes for macOS. Each note is a borderless always-on-desktop window you
type directly into — Times New Roman, adjustable paper colours, headings, bullets, and
checkboxes you can actually click.

## Running it

Open `StickyNotes.xcodeproj` in Xcode and press ⌘R. That's the whole setup — no
package manager, no code-signing certificate, no Apple Developer account. The app requests
**no system permissions at all**.

From the command line:

```sh
xcodebuild -project StickyNotes.xcodeproj -scheme StickyNotes -configuration Debug build
```

The app is menu-bar only (`LSUIElement`), so there's no Dock icon — look for the note icon
in the menu bar.

## Why it isn't a WidgetKit widget

WidgetKit widgets support only `Button` and `Toggle` driven by an `AppIntent`. There is no
`TextField` or `TextEditor` in a widget on any Apple platform — widget extensions are
sandboxed and can't own a secure input session. Since typing directly into the note is the
whole point, notes are borderless `NSPanel` windows instead, which is how every Mac
sticky-note app actually works. A read-only WidgetKit companion is still possible later;
`StoreLocation` is the single file that would need to change for it.

## Architecture

One `NSTextView` (TextKit 2) per note, rather than a Notion-style array of per-block
editors. SwiftUI's `TextEditor` exposes no text layout geometry, no key handling and no
attachments, which makes clickable checkboxes impossible and forces an expensive block
architecture to work around it. `NSTextView` gives cross-block selection, ⌘A, native undo,
correct international input and `exclusionPaths` (so text will flow around the corner curl)
for free.

| Folder | What lives there |
|---|---|
| `App/` | `@main`, app delegate, menu bar |
| `Model/` | `Note`, `NoteAppearance` — plain codable value types |
| `Store/` | JSON metadata + archived `NSAttributedString` text, debounced autosave |
| `Sync/` | Notion push: token parsing, diffing, API client, keychain |
| `Editor/` | The `NSTextView` subclass, its SwiftUI bridge, paragraph kinds, typography |
| `Paper/` | Note shape and corner curl (Phase 2) |
| `Window/` | `NotePanel`, window lifecycle, multi-display clamping |
| `UI/` | SwiftUI note content and chrome |

List markers (bullets, checkboxes) are **drawn into a left gutter** from TextKit 2
line-fragment geometry rather than inserted as characters — `NSTextList` has been broken on
macOS since 14 (FB14700414), and drawn markers can't be accidentally deleted.

### Notes on disk

```
~/Library/Application Support/StickyNotes/
├── notes/<uuid>.json      position, colours, timestamps
├── notes/<uuid>.sticky    the rich text (archived NSAttributedString)
└── trash/                 soft-deleted notes, restorable
```

Text is archived rather than stored as RTF because RTF silently drops the custom paragraph
attributes carrying checkbox state. RTF is the export format, not the storage format.

## Sizes

Notes snap to the macOS desktop-widget grid — a **155 pt unit with a 17 pt gutter**,
measured off a real desktop — so they sit correctly beside real widgets:

| Preset | Grid | Points |
|---|---|---|
| Small | 1×1 | 155 × 155 |
| Wide | 2×1 | 327 × 155 |
| Medium (default) | 2×2 | 327 × 327 |
| Large | 2×3 | 327 × 499 |

## Typing shortcuts

| Type | Get |
|---|---|
| `# ` | Heading |
| `- ` `* ` `+ ` | Bulleted list |
| `[] ` `[ ] ` | Checklist |
| `[x] ` | Checklist, already ticked |

Return continues a list; **Return on an empty item leaves it**. Backspace at the head of an
item outdents, then demotes it to body. Tab / ⇧Tab nest and un-nest.

| Key | Action |
|---|---|
| ⌘B / ⌘I / ⌘U | Bold / italic / underline |
| ⇧⌘X | Strikethrough |
| ⇧⌘L | Checklist |
| ⇧⌘8 | Bulleted list |
| ⌥⌘1 / ⌥⌘0 | Heading / body |
| ⌘K | Add or remove a link |
| ⌃⌥⌘N | New note |

## Using a note

Select any text and a **floating toolbar** appears above it — bold, italic, underline,
strikethrough, heading, bullets, checklist, and ⌘K to link. It's a child window of the note,
so it travels with it.

Hover a note to bring up its chrome. The **⋯ button** is the complete control surface:
style (body / heading / bulleted list / checklist), bold / italic / underline /
strikethrough, font family, text size, text colour, note colour, note size, and delete.

The **✕ button hides** a note rather than deleting it — a close button that destroys data
with no confirmation is a trap. Hidden notes come back from the menu-bar list, and deleted
ones from **Recently Deleted** there.

Checkboxes are clickable; clicking one strikes the line through, and ⌘Z undoes it.

## Notion sync

Checklist items sync one way to a Notion database — new, edited, ticked and deleted items
all push automatically about a second after you stop typing. **Notion Sync…** in the menu
bar takes an internal integration secret and will either build a correctly shaped database
for you, or connect to one you already have — including Notion's own **Tasks Tracker**
template.

Columns are matched by name first — `Due`/`Due date`/`Deadline`, `Category`/`Tag`/`List`,
and so on. Failing that, a column can still be matched by type alone, but only when the
database has exactly one of that type, so the choice is unambiguous. Two selects named
`Priority` and `Effort level` will never have categories guessed into one of them; a
database with no category column simply doesn't receive categories.

Completion maps to a `checkbox` if there is one, and otherwise to a `status` column —
ticking a box in a note moves the task between that column's To-do and Complete groups,
which is how Notion's own task templates model it.

Three tokens work on any checklist line. They stay in the note as plain text; only the
sync layer strips them out of the title it sends:

| Type | Get |
|---|---|
| `@work: ` | Files it under that category instead of the note's title |
| `^fri` | A due date — also `^today`, `^tomorrow`, `^8/9`, `^2026-08-09` |
| `!` `!!` `!!!` | Low, medium, high priority |

The priority marks disappear once you leave the line — the checkbox carries the colour
instead — and come back the moment you put the caret in that line again, so they stay
editable without cluttering a note you're only reading.

Tags render as a chip, a due date gets a calendar mark and turns red once it's late, and
priority colours the checkbox. Setting a priority or ticking a box re-sorts the list —
open items first, most urgent at the top — with the moved lines animating into place
(instantly instead, if Reduce Motion is on).

Notes are per-note excludable from sync via the ⋯ menu, and anything due today or overdue
is collected under **Due & Overdue** in the menu bar, computed locally with no API call.

Sync is one way by design. Notion has no way to push changes into a local menu-bar app,
so editing in Notion won't flow back.

## Status

- [x] Phase 0 — TextKit 2 checkbox spike
- [x] Phase 1 — a note you can type in that survives quit
- [x] Phase 2 — paper shape and corner curl
- [x] Translucent glass paper, ⋯ menu, hide vs delete, menu-bar note list + trash
- [x] Phase 3 — markdown shortcuts, Return-continues-list, Tab nesting
- [x] Phase 5 — first-run welcome note, 30-day trash sweep
- [x] Phase 6 — global hotkey, Spaces, keep-on-top
- [x] Phase 4 — floating toolbar over a text selection
- [ ] Settings window, numbered lists, images, tables

## Requirements

macOS 26+, Xcode 26+.
