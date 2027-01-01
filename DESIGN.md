# Stow — Design Language

## Current creation and entry-point direction — 2026-11-05

Follow [the current Pack/Browser brief](Handoff/pack-creation-direction-2026-11-05.md).
The user wants a Browser-consistent creation workspace, **Pack…** for new output, the original
sentence builder as the primary configuration, and unrestricted format controls inside **More
Options**. Add General Sharing; recommendations must not be hard format restrictions. The
previous compact draft composition and separate Save form from #297 are superseded. Claude Code's
Browser-consistent treatment (#302) is in › New archive draft; Codex owns functional integration. Status-menu Open Tray is removed;
Open Stow/Settings must come to the front. Dock lists existing recent archives directly at the top
of its menu, followed by current windows with the current-window checkmark; recent files do not
require an Open Recent submenu (user correction, 2026-11-06).

## Independent archive windows — 2026-11-06

The user chose one independent window per archive, with side-by-side Browser workspaces and
cross-archive drag **copy** into the destination's pending edits. Source files remain unchanged;
the target supports Undo/Redo and writes only on Save. Reuse the current Browser vocabulary and
composition. Follow [the functional handoff](Handoff/multiple-archive-windows.md) for session,
password, close/quit and staging contracts. Codex owns those functional changes; Claude Code
retains visual and motion ownership. This supersedes earlier single-archive window assumptions.

## Where windows open, and what they keep

A window on screen is never moved or resized by Stow; only the person does that. What decides a
window's frame is how it comes up:

| Window | Opens | Keeps |
| --- | --- | --- |
| Welcome | Centred, fixed 640 × 600 | Nothing to keep: it can't be resized |
| Browser (first archive) | Where and as large as it was left (`NSWindow Frame Browser`); 1120 × 700 the first time | Size and place |
| Browser (another archive) | The front Browser's size, 28 pt down and to the right of it; a step that would leave the visible area starts again from the near edge. With no Browser on screen, the saved Browser frame. Never placed from Settings, Welcome, Glance or a sheet that happens to be key | It doesn't write the saved frame |
| Glance | Where it was last left (`GlanceWindowPlace`), whatever opens it; until it has been moved, or when that place isn't on the screen in use, centred over the full window it takes over from, or on the screen. Always inside the visible area. Never at the pointer: the switch to Glance is at the Browser's bottom left, so that put Glance in the screen's corner (user, 2026-12-25). A second archive's Glance that would land on another's steps 28 pt down and right, wrapping at the visible area's edges, so several opened at once don't hide each other when there is room | Its size (`GlanceWindowSize`), and its place, across archives and launches |
| Glance, already on screen | Comes forward where it stands (the same archive opened again, Open Stow, a question before quitting) | — |
| Create Archive | Where and as large as it was left (`NSWindow Frame Draft`); 980 × 620 the first time | Size and place |
| Settings | Fixed width, 600 pt tall at least; pages never resize it | Its frame (the system's) |

Design snapshots ignore the saved Glance size and place and the draft frame.

## Tray, creation and entry-point functional handoff — #286

The [functional implementation brief](Handoff/286-functional-followups.md) records the new interfaces and bounded
native evidence for #287–#294. Tray gains a master switch and optional residency; the user
reconfirmed outside-click dismissal without an idle timer. Welcome exposes Open/Create/Settings;
New/Create opens an editable draft sharing Pack internals, while gathered inputs keep quick Pack.
Sample leaves production bundles and becomes an explicit browser download. Search gains a
separate Close action. These changes supersede primary Welcome sample placement and mandatory
production bundling; they do not require copying ArcZip's visual composition.

Claude Code owns final visual treatment and motion. The draft workspace, settings form and
functional controls are implementation scaffolding, not approved visual designs. Preserve the
state/routing/close/undo/security contracts in the brief. The current user direction above restores
the Pack sentence for both draft creation and quick Pack. See #286 for task dependencies and #38 for remaining
physical-input/signed-integration checks. No collaborator session or visual acceptance is claimed.

> Working name. Check trademarks before launch.

**Ownership:** Claude Code owns UI visual design and motion. Codex provides interaction
intent and functional constraints; see [AGENTS.md](AGENTS.md) and the
[current handoff](Handoff/ui-motion-claude-code.md).

Stow is an archive tool for macOS. The design goal is not "a nicer file list". It is an app that
answers the three questions people actually have when they meet an archive:

1. **What's in it?** — see contents instantly, preview without extracting.
2. **Is it safe?** — know before extracting whether anything is odd.
3. **What do I do next?** — the right next step is already on screen.

And when packing: **"Will it work on their computer?"**

---

## Principles

| Principle | What it means here |
| --- | --- |
| **Native first** | SwiftUI + AppKit, Liquid Glass, SF Symbols, system font, system controls. No web views, no custom chrome that fights the OS. |
| **Content is the hero** | Keep archive content readable and give navigation, Details and floating actions coherent depth and Liquid Glass treatment. Claude Code owns the surface composition, including purposeful overlapping controls. |
| **Say it in a sentence** | Options are expressed as a readable sentence ("Pack 12 items as ZIP for Windows PCs"), not a dialog of checkboxes. |
| **Trust is visible** | Every opened archive gets a safety summary. Risky things are explained in plain words, not error codes. |
| **Fast hands, no animation** | Keyboard actions and things done 100×/day never animate. Motion is reserved for spatial changes and rare moments. |
| **Forgiving** | Nothing touches the original until "Save". Every destructive step is undoable or staged. |

## Vocabulary (our own — do not borrow competitor names)

| Concept | Name in Stow | Notes |
| --- | --- | --- |
| Main window | **Browser** | File workspace and a fixed Details pane; no left navigation pane in the current direction |
| Information pane | **Details** | File preview, identity and properties; archive information when nothing is selected |
| Compact quick window | **Glance** | Small floating window for a quick look and extract |
| Context actions | **Actions** | Coherent floating action region for the current selection |
| Drop shelf | **Tray** | Floating panel that collects files from anywhere |
| Purpose presets | **"For…" destinations** | Windows PCs · Macs · Linux & servers · Web upload |
| Compression dialog | **Pack sentence** | Sentence-builder with tappable tokens |
| Archive findings | **Archive Info** | Background checks remain; relevant notices appear with the files, ordinary findings are disclosed in archive information. Checkup remains an internal name. |
| Integrity check | **Verify Archive** | Reads the saved archive against its own checksums. Finds damage; never described as safe, scanned or genuine |

**Clarity update, confirmed 2026-10-31 (#229/#230):** remove the permanent Checkup button
and prominent normal-status report. Keep archive checks and concrete notices, without implying
malware scanning or general safety. Archive Info remains reachable from the title menu during
selection; Details labels its archive/file/folder/selection scope. This supersedes the historical
always-visible shield guidance. See the [functional implementation handoff](Handoff/clarity-functional-implementation.md).
The title bar's composition is now #242's floating-path direction, under Browser layout; the
centered-search proposal (#231, PR #241) is superseded.

**Current direction after the user's PR #177 review, 2026-10-24:** the full Browser remains
the default; Glance is optional. (Since 2026-11-02 archives open in the window used last, which is
the Browser until someone switches; see Browser layout › Opening an archive.) The full Browser has a file workspace and **fixed, visible
Details**, with no Details collapse toggle. Remove the separate left folder-navigation pane
from the proposed Browser composition; retain navigation through the files, breadcrumbs,
history, parent navigation and search. This supersedes the earlier optional-left/optional-right
pane studies. Claude Code owns the final visual composition and motion.

The user chose **Actions** as the English public name and confirmed floating Actions. The
bottom action region should contain commands, without repeating the selected filename/size
summary next to Quick Look; those facts belong in Details. The supplied ArcZip collapsed and
expanded action-stack crops are the preferred interaction reference to investigate. Neither
a single enclosing capsule nor fidelity to Codex's earlier mockups is required. See the
[current direction and evidence](Handoff/browser-design-direction-reset.md).

The app, Settings, the More menu, File › Actions and the website say **Actions** (Simplified
Chinese **快捷操作**); [issue #161](https://github.com/skyswordw/stow/issues/161) tracked the
transition. Internal `NextStep*` types and stored preference keys keep their existing names. Preserve explicit
user preferences where compatible with these newer product decisions. The
[earlier product design review](Handoff/product-design-review-2026-10-24.md) retains historical
evidence; its optional-pane composition and mockups are superseded.

### Ellipses on commands

The Mac rule, applied the same way to menu items, buttons in content, floating glass and title-bar
buttons that carry a word: a label ends in **…** when the command asks for more before it does
anything — an Open or Save panel, a sheet, a sentence to finish, a share picker, Settings.

- **Pack…** everywhere (File menu, draft title bar, Tray button and menu, Actions, the close
  prompt): the Pack sentence and then the destination come first. The draft is an untitled
  document, so **New Archive** (⌘N) and **Create Archive** (Welcome, the status menu) open it
  without one, as File › New does in a document app; Pack… is its Save….
- **Save** acts at once and has none; **Save a Copy…** asks where.
- No ellipsis when only a warning follows: **Reset This Page**, **Reset All Preferences**, **Remove
  All Saved Passwords** each confirm in an alert, which isn't asking for anything new.
- No ellipsis when the result opens in place: the format token's **More Options** item opens the
  sheet's own disclosure. Help › Download Sample Archive hands over to the browser.
- Progress text (Saving…, Unlocking…, Adding files…) is a status, not a command.

## Browser layout (#160, #161)

**Floating-path direction (#242, user's choice 2026-10-31).** The user compared interactive
alternatives and chose this one; it supersedes the centered Search of #231/PR #241 and the
plain path-row and bottom-path studies.

- **Title bar.** The archive's name and menu lead, with its password control right after the name
  when encrypted: the lock alone, its words ("Unlock Archive…") in its help and accessibility label. Everything you do with the archive is grouped at the **trailing edge**, in this
  order: **Search → view modes → Delete · Save**. Search is a magnifying-glass button; a click or
  ⌘F opens it into a field that grows **leftward**, toward the name, so the view and editing
  controls never move. It stays open while it has the keyboard or a query and closes when it
  lets go empty. Opening by click grows the capsule over 0.26 s (closing 0.18 s), ease-out with no
  overshoot, stepped frame by frame because the toolbar doesn't follow SwiftUI animations; ⌘F, Esc
  and Reduce Motion change it at once (`ToolbarWidthMotion`). It's the Browser's own field (the
  system toolbar field always settles last, at the window's end) with the system field's
  contracts: one query, Esc clears it and returns the keyboard to the files in one step. Open, it
  carries two controls that never share a glyph (#294): **Clear** is the system field's filled
  circle inside the text, shown only with a query, and keeps Search open with the keyboard;
  **Close** (a plain ×, medium weight) sits past a hairline at the capsule's trailing end in every
  state, so it never moves, and does what Esc does: clears, closes and hands the keyboard back.
  Both are as quiet as the magnifying glass until the pointer is over them (no hover animation),
  with an 18 × 22 pt hit area. A pointer Close shrinks the field like any close (0.18 s); CJK input
  composes in it without filtering on half-typed pinyin, and while an input method is composing,
  Esc is the input method's (it cancels the composition; Search stays open). `TitleBarLayout` gives it room
  from free space first, then from the name (which truncates in the middle), never from the path.
- **Save is an arrow into a box** (`square.and.arrow.down`, as the save confirmation shows), a
  system symbol like Delete's `trash`, so the two share one weight and size; a custom floppy disk never
  matched (user's choice, 2026-11-01). Extract's arrow comes *out* of a bin, so the two read apart.
  Named "Save Changes" with ⌘S in its help. Disabled when there's nothing to save.
- **Extract All is a box with an arrow out of it** (`arrow.up.bin`); **a selection's Extract is a
  bolt** (`bolt.fill`), in the Actions stack, ⋯, the menus and Settings › Actions alike (user's
  call, 2026-11-07, after ArcZip's Mini). The whole box versus the chosen items pulled straight
  out: the two never share an icon, so they can stand side by side. Words kept on both. Pack
  keeps its box.
- **Path.** The floating capsule over the files keeps Back · Forward · Up and the route. A short
  path takes its natural width; the whole route shows while it fits. A deep one folds the folders
  after the archive into a **⋯ menu**, one at a time, keeping the archive it starts from and where
  you are; at the very narrowest only ⋯ and where you are (truncated in the middle) remain.
  Every part stays one click away, and Search opening never takes the path's width.

**Shape (#242).** One set of shape tokens, concentric where surfaces nest, not one radius
everywhere. Details, the path capsule and the bottom capsules all stand **8 pt** (`Radius.windowInset`)
off the window's and the files' edges, so their edges line up, and the top of Details is level
with the top of the path. Details is the panel in the window's corner, so its radius is the
window's (≈ 26 pt) less that inset: **18 pt**. Every floating capsule is 38 pt tall (radius 19,
also ≈ window radius − inset) with 30 pt buttons concentric inside at a 4 pt inset. The system
inspector's own edge (its glass, side shadow and hairline) is replaced by the window's background,
so Details' rounded rim is its only outline: no square strip beside it, no doubled edge. It is the
window's own background material, not a flat colour, so in dark mode it takes the same wallpaper
tint as the files' side and the title bar reads as one surface from edge to edge.

**Scrolled files under the title bar (#364, 2026-11-18).** The title bar stays the window's
background with no bar or hairline at rest, but files scrolled under it no longer show sharp behind
the archive's name and the window controls (`TitleBarBackdrop`). They blur, and the window's own
material washes over the blur, nearly all of it at the window's top edge and 85 % at the title bar's
bottom; both ease out over the top half of the path, so the files soften into the title bar as the
system's soft scroll edge does (ArcZip shows its scrolled icons the same way, as soft colour behind
its title). With nothing under it the band measures within 2 levels of the title bar over Details,
so it can't be seen. Reduce Transparency: the solid window colour down to the title bar's bottom,
fading over the same distance. Increase Contrast: the title bar opaque, with only a 4 pt fade under
it. The same backdrop sits over the new-archive draft's files. No motion: it moves with the scroll.

**Toolbar Search and editing (#215/#216, 2026-10-30).** Search moved from the navigation row to
the title bar (where in the title bar is now #242's, above). The navigation row keeps its whole
width for the path.
Delete and Save sit in their own capsule after the view modes from the moment an
archive opens, disabled when there's nothing to delete or save, so editing is found before the
first edit. Save is the one Save in the full window: with changes pending it becomes a prominent
**Save** pill (accent, with its name). The name unrolls from the icon over 0.26 s (folds back over
0.18 s), stepped like Search so the controls before it slide aside instead of jumping; a key press
or Reduce Motion makes the change at once (`ToolbarNamedAction`). The draft's **Pack…** does the
same, and stays lit behind its own sheet: a prominent toolbar button that goes disabled is redrawn
by the toolbar and blinks out for a moment. The bottom bar keeps the change count, "Nothing changes on
disk until you save." and Revert, and shows saving progress. Glance has no title bar, so its bar
keeps its own Save. Delete stays quiet: it only stages a change. Add Files, Rename and Replace
stay in the Edit menu and the item's context menu. The
[native comparison and functional brief](Handoff/browser-toolbar-search-editing.md) records the
ArcZip observations behind this.

| Region | Holds |
| --- | --- |
| Title bar | Leading: archive name/menu and subtitle, then the password control when encrypted. Trailing: **Search** (a button that opens leftward), view modes, **Delete · Save**. Narrow windows give up the view modes first (the View menu has them, ⌘1–3); Search, editing and password access stay |
| Navigation, floating over the files | Back · Forward · Up and the path; a short path takes only its width, a deep path uses the whole row and folds its middle folders into a ⋯ menu |
| Files | The main surface: grid, list or columns. In the list, the name takes the spare width before size, kind and date grow, and a folder opens under its own row (see Folders open in the list) |
| Details (always there, right) | An inset panel, not a strip of the window, 8 pt off the window's edges with an 18 pt radius. Its heading names the subject with a glyph and words: **Archive Info**, **File Info**, **Folder Info** or **Selection Info**. Then a content-sized preview, the name and kind, and properties as label ↔ value rows with hairlines (Size, Packed file data with the saving underneath, Modified, **Location in archive** stacked under its label at full width: “Showcase.zip › Showcase › Docs”). A note that qualifies a figure sits under that figure, in the accent when it counts unsaved changes. An app leads Developer Verification with the developer, then what was verified. **Archive Info** when nothing is selected: the three figures, the password control, then routine facts and ordinary notes behind More Archive Information. A ZIP's own **Comment** (#327) is one of those facts: its author's words as plain text (never Markdown, links or control codes) in a quiet inset under a secondary “Comment” label, scrolling past about six lines, with a small borderless **Copy** that says “Copied” for a moment. No comment, no row. No toggle, no close button, no action buttons |
| Window switch, floating bottom leading | **Glance** in a glass circle of its own: switching windows isn't done to the archive. Glance has Open in Full Window among its window controls in the same corner |
| Archive capsule, floating bottom trailing | **Quick Look** (eye, icon only) · **Extract All**, fixed and never changing, as in Glance (user's call, 2026-11-07: the full window follows Glance's layout). Quick Look is dimmed until items of this archive are selected, and gone only when hidden in Settings › Actions; Extract All keeps the accent until Actions shows, staying semibold so only its fill fades |
| Actions, just before the capsule | ⋯ More, then the **stack**: the front action in the accent with the edges of the others showing behind it, easing out of the capsule. Quick Look isn't one of the stack's actions here or in Glance (it has the capsule's eye; ⋯ still lists it), so the next flow — Copy to, Open Inside, Install, Extract — takes its slot. No name or size: Details says what's selected. With nothing selected, **Install App** alone when the archive is one app |

**The Actions stack.** The front button is what the selection is most likely for: **Install** for
an app, fonts or an installer package, otherwise **Extract**. The other shown steps wait behind it,
nearest first, and fan out above it, the same width as the front, when the pointer rests on the
stack or its edges are clicked; leaving folds them back, and Esc folds them before it clears the
selection. Only the strip above the front button opens the stack, so a click or an accessibility
press aimed at it can never land on the front action. Pointing only reveals: every action takes a
click, and the existing install confirmations and signature checks are unchanged. The front
button's help tag names what it acts on ("Install App: Harbor Prototype.app"). More (⋯) lists
every action except the front one; **File › Actions** lists all of them, front first, so the
keyboard reaches every action without macOS's keyboard navigation turned on. ⌘E still extracts
from the menu bar whichever button is in front.

With nothing selected, an archive that's one app offers **Install App** for that app, as ArcZip
does. It's the app Stow selects on opening: the only app or package at the top, beside at most
two other items, or any number on a disk image. It shows as a single button, with no edges and
no ⋯, since Extract All is already beside it. Its help tag names the app, and it runs the same
install, with the same confirmations and checks, on that app only. Hiding Install App or Actions
in Settings removes it; File › Actions still lists it. Glance shows Install App just before its
Quick Look · Extract All capsule.

**One step at a time (#161).** While a step runs, its capsule stands where Actions was, and only
Stop ends it part-way. Another extraction, Pack, an install or an archive inside this one waits:
its row-menu item is dimmed, and a double-click beeps. Opening a file and dragging one out go on
beside the running step without a capsule of their own. Try Again repeats exactly what failed,
whatever was previewed or opened since; after a failed drag it extracts that file and asks where
to, as the drop is over.

**Who has the keyboard (#215, #161).** The files do, in the window, Glance and New Archive, from
the moment the window opens, so the arrow keys, ⌘A and typing a name work in every view. Search, a name being
edited or a password field takes it only while it's in use: when any of them is done or gone, by
Return, Esc or Tab, the files have it back. Tab out of a rename keeps the name, as Return does, and
so does a click anywhere else in the files or going to another folder: on empty space the renamed file
stays selected, on another file that one is. A name that can't be used keeps its field. Page Up, Page
Down, Home and End scroll the files and leave the selection alone, as in Finder; ⇧ with an arrow key
extends the selection in all three views, and an arrow key with nowhere to go does nothing.
With macOS's keyboard navigation on, the start window begins on Create Archive, Tab goes through a
whole scrolling list before the buttons around it, and whatever it reaches scrolls into view. A list
in Settings draws the ring while no row is selected to show that it has the keyboard; the files,
which have it by default, don't. The licence text in Settings draws it when Tab brings the keyboard.

**Order and place.** Files are in Finder's own order for the Mac's language, folders first, and so are
search results: names that match, then paths that do. A file's menu on one of several selected files works
on all of them. Changing between Icons, List and Columns keeps the selected file in view. Back and Forward
keep the places visited while a big archive was still being listed.

**A disk image's own window (#344).** An image whose author laid out its Finder window opens on
that window in Icons, at the volume's top: the author's artwork, the apps' own icons and the
"drag here" shortcut where the author placed them, on one rounded card with the panel radius and
a soft shadow. Artwork and icons scale as one, never stretched, from full size down to half; past
that the files scroll. Names keep Finder's look: plain text over the artwork, dark or light by
what's under it, in the accent capsule when selected. Items the author didn't place sit under the
card in **Other Items**. The shortcut shows the real folder's icon and lights in the accent, with
a little give (`Motion.target`), only while this image's app is held over it; dropping there runs
Install App with every check. Nothing installs by selecting, pointing or starting a drag. List
and Columns, Search and folders inside the volume browse as usual; someone who picked another view
before the canvas arrived keeps it. An image without a usable layout opens on the plain grid.
As in ArcZip, the window stays on its opening status until the layout is read (up to 5 s), so
the image arrives as its author's window rather than as plain icons that turn into it; a slower
read shows the files first and fades the canvas in. Apps anywhere in any archive show their own
icon (the one their Info.plist names) in the grid, the list, Columns, Details, Glance and drag
images; the generic app icon only stands in until it's read, or for an app with none Stow can read. Glance
shows the same window, scaled to fit, as ArcZip's Mini does, with the same drop target and Install App.
An archive tool shows everything in an image: its window dressing (`.background`, `.DS_Store`,
`.VolumeIcon.icns`, the Applications shortcut, drawn as the folder it points at and called a
Shortcut) is listed by default, dimmed like helper items, as ArcZip lists it. A switch at the
far end of the path's row (Browser and Glance), in its own glass, says how many there are (“4 shown”,
lit like Pin on Top; “4 hidden” with the eye crossed out) and flips them, as View › Show macOS
Helper Items (⇧⌘.) does; it appears only where there are some, and not over the installer window. The last
choice is remembered: the next disk image opens the same way (`browse.showsDiskImageHelpers`, shown
until someone hides them). Other archives open with them hidden, as before. It never lands on the canvas, never counts as the image's app, and
Extract All still leaves it out; choosing one on purpose extracts it. File-system bookkeeping
(`.fseventsd`, `.Trashes`, HFS+ private data) stays hidden.

One prominent action at a time: Extract All carries the accent while Actions is down; once
Actions is up, for a selection or an archive's app, the stack's front does and Extract All stays
put, unaccented (in Glance it keeps its weight and only the fill fades; see Glance layout). While
changes are pending or being saved, Save (or Save a Copy…) is the one, and both give up the accent
in either window. An empty archive has none (#497). Archive facts live in one place, Archive Info, reached from Details with nothing
selected and the title menu. Everything floating shares one family: glass
capsules, buttons concentric inside them (button radius + inset = capsule radius), all 38 pt tall.
Details is a solid reading surface with the same light rim, brighter along its top edge.

**Actions' states, all in the same place.** Ready is the stack. A step that has started but measured
nothing yet (a password, the engine starting) shows its capsule with a turning ring and no
percentage; then the ring fills with the percentage beside it, and Stop. Done says where things
went, with Show in Finder; a failure grows into a card with what happened, its one action, Copy
Details, Report… and Dismiss. Stopping leaves nothing behind and the stack comes straight back. While a step
runs, Extract All waits, dimmed, its help tag saying why; while the archive is still being listed,
Actions and Extract All are dimmed the same way. A dimmed stack button gives up the accent rather
than fading. In a narrow window the words give way first: stacked labels shorten in the middle
(280 pt at most), a failure card puts Copy Details under its action, and several results inside
other archives say only "Select one result to show it".

**Dragging files out and in (#332, replacing draft #320).** The list and Glance drag the way
Finder's list does, because the table itself starts the drag (its own gestures choose between a drag
and a range selection; a second watcher beside them made later drags select). From a selected row
the whole selection goes, as many times in a row as you like; from any other row that row alone goes
and becomes the selection. The drag image is each row's icon and name lifted from where they sit, not
the Size, Kind and Modified cells; several rows travel as a list under the pointer, one name per
line, and the system adds the count (the default pile printed the names over each other). Columns
are rows too and travel the same way; the icon grid's tiles travel as Finder's icon view's, a pile
of their pictures with the count (ArcZip Mini shows the same pile, without names, for every view).
Where a drop would do nothing (an archive's own items over the folder they're in) nothing lights up and the
items slide back to their rows; over another folder of theirs they move (› Grouping and moving). Over another archive's list, a folder's row takes the drop into that
folder with the system's row highlight; anywhere else the files surface draws the accent edge it
shows over the path and floating controls, meaning the folder on show. (The table's own outline
for that was square inside the rounded window and ran under the path capsule, so it is turned off.) The icon grid and columns follow the same rule with the accent edge: a folder
tile or row is a target of its own, a file is not (the surface or column around it lights up
instead). Peek stays away while files are being dragged and for 0.6 s after a drop lands, so a
drop never opens a preview the pointer didn't ask for; the next hover waits the usual delay.

**Hover media (#323).** A playable clip in a hover card plays at once, **muted and looping**, at its
own shape (no letterbox), with AVKit's inline controls for pause, scrubbing and sound; its still
frame stays under the controls until the video has moved, so the card never flashes black. Audio
keeps its artwork, title and length, with the system's control bar underneath, and **waits for
Play**: sound nobody asked for is never a glance. Under Reduce Motion a clip waits for Play too.
The pointer may rest on the card (moving onto it no longer closes it), and presses inside it are
the player's; leaving the card, or pressing anywhere else, closes it and stops playback. Details
keeps the still and its length; Space still opens Quick Look.

**Opening an archive (#265, user's choice 2026-11-02).** Finder, Quick Look, Recent and a drop on
the welcome open an archive straight into its window, picked before anything shows: the window used
last (the full Browser until someone switches to Glance, and still remembered after Stow quits), or
always the Browser, or always Glance, as Settings › Glance says. The welcome never shows in between;
launching Stow without an archive still shows it, and design snapshots never change the remembered
window. The Browser comes up already in its own shape: its title bar's height with the bar hidden,
the traffic lights where they'll stay, and the archive's name and kind ("ZIP archive") where its
title menu will be. Details' panel is already there, empty (#497). The files, the path and what
Details says arrive with the listing, which only adds the chevron and the file count to the title. A
read that takes longer than 0.4 s fades in a small spinner and *Opening “Harbor.zip”…* in the middle,
with Cancel (Esc); Glance shows the same words above its window controls, and its Close stops it. A
quick open shows neither.

## Tray dismissal — direction confirmed 2026-11-04

The user accepted outside-click dismissal for an unpinned Tray and **Keep Tray Open**
for persistent display. A manually opened Tray must not disappear just because time
passes or the pointer leaves. The local functional implementation removes idle dismissal;
pinning controls persistence, not window level. Keep drag reveal, protect active drags
and Tray-owned dialogs/previews, and retain explicit Close/Escape while pinned.
Successful drops stay visible for confirmation until the next dismissal action.

The [current Tray brief](Handoff/tray-keep-open-2026-11-04.md) separates confirmed
decisions, native ArcZip 1.2.1 evidence and engineering requirements. It supersedes
older idle-dismissal guidance, not the actual-home drag activation contract.
Codex / Grok Bot owns behavior, state, tests and accessibility semantics; Claude Code
owns visual expression and motion.

**How it looks (#282).** Back, Keep Tray Open and Close are Glance's circular window
controls (`ActionButtonStyle`, 26 pt, hover fill). Kept open is `pin.fill` in the accent
inside an accent ring, the same on-state as Glance's Pin on Top, so it reads by shape as well
as colour; not kept open is the plain `pin`. Close stays right beside it: it still closes a
Tray that's kept open. Clicking the pin says what changed for 2 s in a small glass capsule
hanging under it — *Stays open until you close it* / *Hides when you click elsewhere* — that
takes no clicks and covers only the top of the first row. The help tags say the same at more
length, and Settings › Tray explains it in the Showing and Hiding footer (no setting of its
own any more). Chinese calls the Tray 托盘 everywhere and the pin 保持打开.

**Files that can't be used (#393).** A row stays where it is when its file goes missing, so
nothing on the Tray moves under the pointer: its icon fades to 45 % (the type's icon stands in for
a file that's gone), its name turns secondary, and the size line becomes the reason after the
system's yellow caution triangle — *Can't be found*, *In the Trash*, *“Backup” isn't connected*,
*Stow can't read it*. A renamed or moved file simply takes its new name. An action that needs such
a row says so in the footer in place of the summary, laid out like a failure (triangle, title, one
sentence, × that Esc also closes): *“Kickoff.key” isn't available* or *3 items aren't available*.
Under it, side by side, **Remove from Tray** and the way on — **Pack the Rest…** / **Extract the
Rest** / **Collect the Rest…** when the action has other rows, otherwise **Locate…** for one file
that can be found again. The labels name no count, so both fit the 300-pt footer in English and
Chinese; the title has already said what's left out. Quick Look, Share, Show in Finder and drags
leave unusable rows out quietly and only ask when nothing is left. More lists **Locate “Name”…**
for one such selected row. The summary line is unchanged: adding a count there cut Pack All
Shown… short.

**Save To (#319).** The command is listed in More and the context menu only while one temporary
result is the target; it isn't a dimmed line for ordinary files. While it copies, the footer shows
the progress ring, “Saving Tray result…” and Cancel in place of the summary; afterwards the note
reads **Saved in “Folder”** with Show in Finder, like the note after Collect. Collect shows the same
footer with “Collecting files…” once copying has taken 0.3 s. In a batch, the
password sheet's Cancel becomes **Skip Archive**, and its two sentences each fit one line.

## Glance layout (#159)

Glance is the Browser made small: the same archive, folder, selection and history, the same
floating family, and no Details or Search. It's **borderless**, as ArcZip's Mini is (user's
choice, 2026-10-27): no title bar and no traffic lights. The archive is named in a header inside
the window and the folder in a bar under it, with Stow's own pieces.

**Selection scope when switching from Columns (#160):** Columns can select a folder in
one column while showing its contents in the next. Glance shows that folder's parent list
with the folder selected, so selection actions always refer to a visible row. Returning to
Columns opens the currently selected folder's contents again; selections and navigation made
in Glance take precedence. These presentation transfers add no Back/Forward history entries
and retain the archive level and Browser view preference.

| Region | Holds |
| --- | --- |
| Header (no title bar) | The archive's format badge (32 pt), its name semibold with “ZIP archive · 17 files” under it, wherever you are inside it; when encrypted, a 20 pt lock badge right after the name: accent-filled while locked, a spinner while a password is checked, a quiet open lock once one has worked. Dragging the header moves the window, except by the badge, which drags the archive (see Dragging the archive); the window keeps its title for the Window menu |
| Navigation, floating under the header | The Browser's capsule: Back · Forward · Up │ the path from the archive down, running the window's width (no Search beside it); a deep path folds its middle folders into a ⋯ menu and keeps where you are in view (#242). After it, in their own glass: the hidden-items switch when there are any, and **Icons · List** (#370), the Browser's two symbols as a segmented switch (⌘1 / ⌘2; not over a laid-out installer window, which has its own layout). Settings › Glance sets the default for new archives |
| Icons | Compact tiles, not the Browser's: 100–132 pt wide, 124 pt tall with a 60 pt thumbnail, 12 pt apart and a 16 pt margin, so a 440 pt Glance shows three across where the Browser's tiles fit two |
| Files | Name and size, straight on the window's one surface: Liquid Glass with a wash of the window colour for legibility, or classic frosted (Settings › Glance); solid under Reduce Transparency. No card, no frame. The badge and the list's disclosure column share the 16 pt margin; folders open in place as in the Browser |
| Window controls, floating bottom leading | **Close** · **Pin on Top** · **Open in Full Window** in one glass capsule of icon buttons, like the navigation capsule's. Pinned: the pin fills in the accent with a ring round it |
| Archive capsule, floating bottom trailing | **Quick Look** (eye, icon only) · **Extract All**, in one glass capsule that never moves or changes (user's call, 2026-11-07, after ArcZip's Mini, whose Preview · Extract All capsule stays put and dims Preview with nothing selected). Quick Look is dimmed until items of this archive are selected; its help tag names them. Extract All carries the accent until a selection's action shows; while changes are pending or saving, the bar's Save has it instead; it stays semibold either way, so only the fill fades and the capsule keeps its width. Without room for its words, Extract All keeps its icon alone. File › Extract All is ⇧⌘E (#249) |
| Selection's action, just before the capsule | The front action alone — **⚡ Extract**, or Install App for an app — easing out of the capsule; no stack edges and no ⋯ (no room beside the capsule at 440 pt): a row's right-click menu and File › Actions list every action. Supersedes #248's one extraction button at a time: with Extract's bolt, Extract and Extract All no longer read as the same button. With nothing selected, an archive that's one app shows Install App here. A step's progress takes this place |
| Under the files | The full window's unsaved-changes, changed-on-disk and no-longer-there bars, and the one for a file edited in another app |

**Colorful window controls** (Settings › Glance) fill the same three buttons, in the same
capsule, with the traffic lights' colours: red Close, yellow Pin on Top and green Open in Full
Window, their symbols always showing, dark as the traffic lights' are (white wouldn't read on
yellow). Nothing moves or changes size when the setting changes. Pinned adds a darker ring round
the pin's button. Not ArcZip's separate circles (user's call, 2026-10-27): the capsule keeps the
window's controls one group, and a compact Extract All would otherwise read as a fourth window
control.

Glance asks for a password with a card in the window, as ArcZip's Mini does, over everything else
dimmed; see Encrypted archives.

## Encrypted archives (#104)

One lock, the same in every place it shows, and it never moves when its state changes:

| State | Title bar (full window) | Glance header | Archive Info | A locked file's preview (Details) |
| --- | --- | --- | --- | --- |
| Locked | The lock glyph in the accent, on the title bar's plain glass button: findable, but not a second filled accent beside Extract All | 20 pt badge filled with the accent, white lock | Accent lock, “Encrypted”, **Enter Password…** in the accent | The file's icon with an accent lock badge, the reason, **Enter Password…** |
| Checking | A small spinner in the lock's place; clicking it cancels | Spinner in the badge; clicking cancels | Spinner, “Unlocking…”, **Cancel** | The button keeps its size, shows the spinner and “Unlocking…”; clicking it cancels |
| A password has worked | The open lock, quiet (secondary) | Quiet open lock on a faint circle | “Password available”, no action (a ZIP can still have files with another password) | The preview itself |

**Asking.** The full window asks in the system sheet (`PasswordSheet`, 460 pt). Glance is narrower
than that sheet (440 pt, 400 at the least) and has no title bar for a sheet to drop from, so it asks
with the same card *in* the window: centred, the window colour with a hairline rim and a soft
shadow, everything behind it dimmed (black 20 %, 36 % in dark) and taking no clicks. A sheet on Glance, the
Pack sheet for one, is in front of the card and works as ever (`staysOnOverPasswordCard`). The card fills
the window less a 12 pt margin, at most 420 pt, and puts its footnote on its own line, under the
words, above Cancel · Unlock. Same words, field, Show password, keys (Return unlocks, Esc cancels)
and answers as the sheet. A rejected password says so right under the field. While a password is
checked the card is gone and the lock spins: the checking belongs to the lock. If it's wrong the
card comes back where it was, only fading in, so asking again doesn't look like a new start.

**Preparing a preview.** An encrypted file's Quick Look waits until it's read, so the window can
ask for the password first. For anything that takes a while, a small glass capsule (32 pt) floats
over the top of the files, under the path: *Preparing “Report.pdf” for Quick Look* (or *Preparing 3
files…*) with Actions' ring, turning until the engine measures something, then filling with the
percentage beside it, and **×** to stop (so does Esc, as before). It waits 0.4 s before showing, and
the wait starts again after a password is typed, so a quick read never flashes it; it stays hidden
while the password is asked for. It isn't a step: it takes nothing from Actions' place, and Extract
All stays ready. With many files selected, the first eight are read ahead and the rest as the panel
comes to them, each with its *Extracting…* page until then.

## Settings layout (#162)

Thirteen pages are too many for toolbar tabs, so Settings is System Settings' shape: a fixed sidebar
beside one page. The window is 756 pt wide (a 196-pt sidebar, a 560-pt page) and keeps its size
when the page changes; a long page scrolls, and the window can be made taller (its width is fixed).
Switching pages doesn't animate.

| Sidebar group (`SettingsCategory`) | Pages |
| --- | --- |
| General | General: appearance, the Browser's first view, app language, updates |
| Archive work | Extraction · Installing · Packing |
| Interaction | Actions · **Glance** · **Tray** · Previews |
| Security | Passwords |
| System integration | File Types · Finder & Permissions |
| Advanced | Advanced (cache, reset) · Licenses |

The groups are separated by space, not headings, so no heading repeats the name of the only page
under it. Every page is a grouped form: one choice per row, its explanation in the section's
footer right under it, no boxes of our own. Plain sidebar symbols, no coloured tiles.

- **Actions** keeps the master switch first, then a **Preview** (#161): pick a sample selection
  (two photos, an app, fonts…, or nothing selected in an archive of one app) and a small drawing
  shows the Browser's stack twice — at rest (More ⋯, the front action, the edges of the others
  above it) and fanned out (what pointing at it or clicking the edges shows). Two rows under it
  say what each menu holds: More (⋯) is every action but the front one; File › Actions is all of
  them. Recomputed from the toggles below. The drawing is flat (no glass), smaller than the real
  buttons and takes no clicks, so it reads as a picture, not a control; VoiceOver reads it as one
  sentence (what's in front, what's behind it).
- **Packing** (#319) keeps **Pack for** first (**Last Used** until someone chooses a purpose), then **Format and compression**: one row per
  purpose, its name leading, the format menu and the compression menu trailing in two aligned
  columns. The footer says format and compression changes in the Pack window stay with that archive. A format that
  doesn't compress (TAR) shows Store, dimmed, with the reason as its help. Split, Verify and CPU
  threads follow in their own group, on the page without scrolling.
  **Leave out of archives** (#446) comes last. Each rule is a row that reads as a phrase ("Folders
  named “build”") with a pencil and a switch, so the list says what it does without columns or codes.
  **Add Rule…** opens a sentence in a popover: Leave out [anything · folders · files] [named · ending in
  · matching], one field, and a line that explains or corrects what's typed. **Suggested Rules** is a
  menu of checkmarks: developer folders, logs and .DS_Store are offered, never on by themselves, and
  `.git` isn't among them because leaving it out loses history. ArcZip keeps its rules in a separate
  Manage Exclusions window and also takes files dropped into it; here they're part of the page.
  **Presets** (#448) sit between the two. A row is the preset's name over what it packs, in the Pack
  sentence's own words ("ZIP for Windows PCs · With a password · …"), with the rules' pencil and a menu
  for Duplicate and Delete…. The pencil opens a sheet: the name, the choices people make most, then the
  file name with its **Insert** menu and a live example, and the folder. Choices made under More Options
  that have no control there are named under them, never dropped. Reset leaves presets alone, and says so:
  people made them.
- **Finder & Permissions** has a **Finder Menu** section (#451) under the menu's own switch. A
  segmented control picks what's selected in Finder (Files or Folders, One Archive, Several
  Archives), and the list below is that menu: the same names, symbols and order, one line on what
  each action does, a small switch, and a grip. Rows are dragged into order; ⌥↑ and ⌥↓ move the
  selected one, and its context menu has Move Up and Move Down. Actions that are off stay in the list
  in their place. Add to Tray is dimmed while the Tray is off and says so. **Group in a Stow
  submenu** follows the list and applies to all three; Restore Defaults is under the footer, dimmed
  until something changed. The list never scrolls inside the page.
  **The menu starts short** (#572): *Compress with Stow…* for files and folders, *Extract Here*, *Extract To…* and
  *Open in Stow* for one archive, the first two for several. Packing an archive again is rare, so that is off for
  archives until it's turned on here. No later action joins the standard menu; it's listed here, off. A submenu isn't
  the standard, because it adds a step to every extraction.
  Packing presets are rows here too, once there are any: *Compress with “Client Delivery”…* over what it
  packs, in the words Settings › Packing uses. New ones come last and off. In Finder the ellipsis keeps
  its meaning: the Pack window opens with the preset picked, ready to pack. If that preset was deleted
  since, the window says so in red under its preset line and starts without one. A preset that packs at once
  (below, under Packing presets) has no ellipsis unless it asks for a folder or a password.
- **Favorite Folders** is the section under it: each folder's name over its path, as in the other lists of
  folders, with **Remove**, and **Add Folder…** below. A folder added there is on in the menu at once,
  under Extract To…, for one archive and for several; the switch and the order are in the list above, like
  everything else in the menu. *Extract to “Projects”* has no ellipsis: it extracts without asking, with
  progress in the panel as Extract Here has. If the folder can't be used, a card says that nothing was
  extracted and offers **Choose Folder…**.
- **An app that takes another one's place (#570).** Nothing touches the installed app before the answer to
  *Replace the installed “…”?*. When not everything in the new one came out of the archive, the question is
  another: *The new “…” is incomplete.*, with **Cancel** as the default beside Keep Both and Replace Anyway. An
  open app is refused before anything is extracted; Stow itself isn't told to quit and install again, but
  where its updates are. When the old one can't go to the Trash, the card names it and doesn't blame the
  archive. **Choose Another Folder** always opens a panel; fonts work in one folder only and don't offer it.
- **Installing** and **Finder & Permissions** show folder access the same way (#162): a folder
  symbol, the folder's name over its path (home as `~`), **Forget** on the trailing edge, and the
  same footer sentences about subfolders and what Forget does. The first-open-check toggle's footer
  is two short paragraphs: what the check is, then when to turn it on.
- **Passwords** lists saved passwords in the folders' row, with a locked-document symbol and the
  archive's name over the folder it's in (the name isn't repeated in the path), or a name somebody gave
  it over the whole path, which then says which archive it is. It's a list that
  selects like any other on the Mac (#324): click, Shift-click, Command-click, ⌘A. So the rows have no
  button of their own. **Remove** under the list, the Delete key and the context menu all ask once, in
  one alert that says how many go and that the archives themselves stay as they are; **Remove All Saved
  Passwords** asks the same way. What can't be removed stays listed and selected, with a caution line
  under the list saying so. Seven rows show whole; past that the list scrolls by itself, half a row
  cut off, so Remove stays beside it however many there are. Nothing moves when rows go.
  **Search** is a row above the list, there only once the list scrolls: until then every entry is in
  view. It looks at the name, the archive and its folder, and the list keeps its height while someone
  types, so nothing under it moves. A row it hides is no longer selected, so Remove never takes one
  that's out of sight.
  **Edit…**, a double-click, Return or the context menu opens one entry in a sheet: its name, with the
  archive's as the placeholder, and a new password, typed twice or seen while it's typed. An empty
  password field says *Unchanged*. The sheet never shows the saved password, and its footer says that the
  archive keeps the one it was made with. Showing and copying a saved password are left out on purpose:
  Keychain Access does both behind the Mac's own authentication, and lists the entries by the same names.
- **Glance** starts with where archives open: **Open archives in** Last Used Window (the default),
  Full Browser or Glance, its footer saying what Last Used Window remembers and that ⌥⌘G moves an
  open archive between the two (see Browser layout › Opening an archive). Then, under Appearance,
  the window material and colourful controls. While Reduce Transparency is on, the
  footer says Glance is solid whatever is chosen; the choice itself is kept.
- **Tray** (#288) has its own page, like Actions: the master switch **Enable Tray** first, with
  a footer that says what it means once Stow's last window closes (on: Stow keeps running without
  a Dock icon so the Tray stays ready; off: Stow quits once its work finishes) and that opening at
  login lives in Finder & Permissions. Then **Showing and Hiding**: the menu-bar icon (its
  subtitle says files can be dropped on it and Control-click opens Stow's menu), drag reveal (its
  subtitle says to hold files over the icon; it's disabled without the icon, the only drag target), and ⌥⌘T as a
  read-only row; the footer says how the Tray hides and that the pin keeps it open, plus that ⌥⌘T
  reaches it when the icon is off. Then **Appearance** with the border colour. While Tray is off everything
  under the switch is disabled and its words go tertiary (a grouped form greys a disabled
  switch but not its title); the values are kept. No idle timer, by the user's choice (#286).
  The status item's Control/right-click menu is native and short (#290): Open Stow,
  Create Archive · Settings… (straight to this page) · Quit Stow, no key equivalents shown.
- **General** shows the language in use and folds the macOS how-to into a disclosure.
- File Types drops its own heading in Settings (the title bar names the page); its standalone
  scene keeps it. Its introduction lines up with the form's headers and footers, and its buttons
  with the edges of the list's cards.
- In Simplified Chinese the page is **访达与权限**, macOS's own name for Finder, like every other
  Finder string on that page and in Welcome.

## Grouping and moving (#564)

The same in a new archive and in one that's open and can be changed. Only where things are in the archive
changes: the originals of a new archive stay, and an open one is written on Save.

| What | Where |
|---|---|
| **New Folder** (⇧⌘N) | Edit menu, and the menu of empty space. In the folder on show |
| **New Folder with Selection** (⌃⌘N) | Edit menu, and an item's menu. In the deepest folder that holds all of the selection |
| **Move To…** (⇧⌘M) | Edit menu, and an item's menu. A small window with the archive's folders as a tree: type to find one, arrows and Return to choose |
| A drag | Onto a folder's row or tile, a column, or a folder in the path, which is the way up and out |

- The new folder is named in place at once, as in Finder. Its name belongs to making it, so one Undo takes both
  back. Esc keeps "New Folder".
- One gesture is one change and one Undo, however many items move. Undo and Redo bring back the selection, and
  the window stays with the folder it's in when that folder moves.
- What moved is selected where it shows; otherwise the folder it went into is, or the nearest one in sight that
  holds it.
- A name that's taken where it goes asks once for all of them: Cancel, Replace, Keep Both (the default, which
  numbers them). Moved items never replace each other, and Replace isn't offered when it would take away
  what's being moved.
- A selected folder brings what's in it, also when some of that is selected too. Nothing goes into itself.
- A drag within an archive moves. To Finder, another app or another archive it stays a copy; a new archive's
  items, whose originals are in Finder already, only move within it.
- The commands stay in the Edit menu for an archive that can only be read, where they say why; its items' menus
  leave them out and its own items light up nothing.
- There's no Cut and Paste for this: the clipboard would then hold paths that mean nothing outside the archive.

## New archive draft (#293, revised 2026-11-05)

The current contract is [Pack creation direction](Handoff/pack-creation-direction-2026-11-05.md).
New/Create opens one editable draft of real sources; **Pack…** opens the same sentence builder
as quick Pack. Name/format choices carry through unchanged unless the user changes them. The
More Options controls bind to that same state and expose all supported output formats without
silently changing the recipient. General Sharing adds a neutral cross-platform purpose. Existing
archive edits retain Save. Cancel/failure preserves the draft and source access; success opens
the real archive. The title format menu uses direct actions rather than an inline picker nested
inside a menu.

**Layout (#302).** The draft is the Browser with an archive that has nothing in it yet, as ArcZip's
Create Archive is its browser over an empty archive (inspected natively 2026-11-05: the same view
modes, Delete, Save and Search in the title bar, Back/Forward/Up with the path, the list's columns,
Add Files at the bottom and its details pane). The user asked for the same consistency with the
Browser after the first #302 pass trimmed the title bar. The previous #297 card/heading
composition and its separate Save form are superseded.

| Browser | Draft |
|---|---|
| Title: name ⌄ over "ZIP archive · 28 files" | Name (a field that reads as the title) and the Pack sentence's `.zip ⌄` token, over "Not packed yet · 5 items · 884 kB before compression" |
| Search · Icons/List/Columns · Delete · Save | The same controls in the same capsules: Search (the draft's names), the view modes (⌘1–3), **Delete** (trash; takes items out of the plan, ⌘⌫, Undo puts them back) · **Pack…** (prominent and titled once there's something to pack, icon-only and disabled while empty) |
| Path capsule: Back, Forward, Up, archive › folders | The same, starting at the archive-to-be (`Harbor Handoff.zip`) |
| Icons, List, Columns | The same three, from the real originals: Finder icons and Quick Look thumbnails (icon mode), Finder's kind and date. A double-click opens a folder; Search lists matches with where they are |
| Bottom-leading glass: Extract All | **Add Files…** (hidden while empty, where the centred button is the one prominent action) |
| Bottom-trailing: Actions / activity | Packing's progress capsule |
| Details: Archive Info / File Info / Selection Info | The same panel and headings. Archive Info: badge, *Files to pack*, *Total file size — Before compression*, *Archive file size — Known after packing*. File Info: thumbnail, kind, size before compression, date, *Location in archive*, *Original location*. Nothing claims a packed size or a password before Pack makes them |

- Adds join the folder on show, or the one they're dropped on. The window goes to where they landed, and
  the new rows ring in the accent for 1.2 s; so do rows that Undo brings back.
- **Folders, names and moving (#564)** work as in an open archive (› Grouping and moving).
- Empty: the Browser's empty-content layout inside a dashed edge with Details' radius and inset;
  the path capsule, Search and Delete show but are disabled.
- A drop anywhere on the files column (path and floating glass included) draws an accent edge with
  a light tint at the same inset; promised files (Mail, Photos) land anywhere in the window. The
  list's table is its own AppKit view, so it takes drops itself (`DraftTableDrags`), as the Browser's does:
  a folder's row lights up for that folder, and anywhere else the same accent edge.
- Opening a folder (double-click, or Return in the list) clears the selection, so Details doesn't
  describe the folder you're standing in. Columns keep the selected folder, as Finder does.
- Problems sit under the path in the Browser's notice position.
- **Files that changed since they were added (#565).** Pack… looks at every file again before its window
  opens, and once more when its Pack button is clicked. Saving an open archive does the same with the files
  added to it. A file that's another version is named in a question card, with its size and date when it was
  added and now, and *Use Current Version* is the default. Cancel writes nothing and keeps the list, the
  selection and Undo. An answer counts for that version: Undo doesn't bring the question back, another
  change does. What's gone, or is something of another kind now, can't be agreed to: a notice names it. Tags
  and permissions don't count, nor does Finder's `.DS_Store`. New files in a folder that was added aren't
  noticed: the list shows what goes in. Quick Pack and Quick Compress take files as they are when they pack them.

Preserve file selection, add/remove/undo, source safety, keyboard routing and system
display/motion preferences.

## Archive workflows (#366, #367, #377)

**One Pack sheet at a time.** What's set up in an open Pack sheet is never replaced. Another request
for the same window (Finder's menu, the Tray, a folder dropped on the Dock icon) brings that window
forward and opens its own sheet once this one closes. An archive opened while the welcome has a
Pack sheet, or asks for a password, gets a window of its own. The welcome goes once that's answered
and it has no progress or results left to show. It also comes up beside open archives when an
extraction without a window, such as one from Finder's menu, needs a password.

**One archive or one per item (#366).** Said in the Pack sentence and, since the user couldn't
find it there (2026-12-21), also by a segmented **One Archive / One per Item** at the end of the
Save as row, where the name or names it leads to are listed. Its chosen side is grey, so the accent
stays with *Pack…* (#497). Both set the same choice. In the
sentence, with several items the subject is a token, “Pack **7 items** as a ZIP…” (the default, one archive)
or “Pack **each of the 7 items** as a ZIP…” (zh “将**这 7 个项目分别**压缩为…”); its menu says
*All in One Archive* / *Each in Its Own Archive*. Separate packing has no one name to type, so the
Save as row lists the names the archives will take (the first two, or one when two don’t fit, then “and 5 more”; all of them
in the help tag) at the field's height, and the footer says “7 archives, about 27.3 MB in all”.
ArcZip has no counterpart in its Create Archive sheet (checked natively 2026-11-21: purpose cards,
format, level, password, and Advanced Options with only Mac support files and Split Volumes), so
this choice is Stow's own.

**Who an archive is for, to begin with.** The user's call (2026-12-21): Macs, the person's own
platform, then whoever the Pack window last packed for. Only the purpose is remembered, and only
once packing starts; everything else about a job stays with that job (#314). A purpose chosen in
Settings › Packing leads instead. Quick Compress has nowhere to say who it packs for, so it uses
the one chosen in Settings, or Macs, and never the last one.

**Packing presets (#448).** The Pack sentence stays the centre: a preset fills it in and never replaces
it. Until someone has made one, the sheet has nothing new but **Save as Preset…** at the end of More
Options. With presets, one quiet line sits above the sentence, in body text with the sentence's tokens:
“Preset **None** ⌄”. The sheet opens on None unless a preset was picked in Finder's menu, so whoever
doesn't want one today does what they always did, and packing with one doesn't change who the next archive
is for.
- **What a preset's changes do is always said and always the person's choice.** Once anything differs
  from the preset, “Changes **Use Once** ⌄” appears at the end of the same line. Use Once is what happens
  without a decision; the others are *Update “Client Delivery”*, *Save as New Preset…* and *Undo Changes*.
  The amber pencils and Reset in More Options compare with the preset too, while its purpose is kept.
- **A password** is asked for each time, or it's a saved one (#324): the preset's editor lists them by
  name under Password, and saving a preset from the Pack window offers the same choice. Picking the preset
  fills the field as picking from *Use Saved Password* does, and never puts it on screen. Another preset, or
  None, takes it out again. If that saved password is gone, the field is empty, a caution line says so and
  Pack waits; the preset's row in Settings says the same. A preset that asks each time goes on asking,
  whatever answered it for one archive.
- **Save as** shows the name the template gives, ready to be changed for this one archive. A name someone
  typed is never lost: it becomes what the template calls the item name.
- **Save in** appears under it only when the preset has a folder: the folder as a token (Choose Another
  Folder…, Ask When Packing) and its path. Then the button is **Pack**, without an ellipsis, since nothing
  more is asked. A folder that can't be reached is a caution in that row, the button is **Pack…** again,
  and Stow asks. It never picks another folder.
- **New Preset** is a sheet, not a popover: choosing its folder opens a panel, which would close one.
- Something a preset asks for that its format can't do leads the report as a caution, a wanted password
  above all.
- **Pack at once from Finder's menu** (#567) is a switch in the preset's editor in Settings, under the name and
  folder it relies on; off for every preset until someone turns it on. New Preset in the Pack window doesn't
  have it: that sheet stays short. While it's on, what the Pack window would say about every such archive
  (*File Explorer may not open it*) is under the switch, since that window won't be there to say it. The
  preset's row in Settings names it with its other facts.
  Picking such a preset makes the archive behind Finder, with the panel and the result selected as Quick
  Compress has them. It asks only for what's missing, one card at a time and the password last: a folder, what to
  do about a name that's taken, a password. **Choose a password for “…”** has the Pack window's own field, with
  Suggest and the saved ones. Cancel in any of them, or in macOS's Keychain question, ends it with nothing made.
  When something needs a look, the Pack window opens with the preset picked and says it where it always
  does: a preset that's gone or asks for what its format can't do, a folder that can't be reached, rules that
  can't be read or leave nothing, links that would be left out.
- ArcZip pins presets as favourites and gives them icons; Stow has neither. They can be added to Finder's menu (#451).

**Separate packing's results.** The batch panel's form (`BatchStack`), centred where the pack
capsule sits and lifted over an open archive's bottom row: a headline in words (“Packing 2 of 5
archives”, “3 archives packed”, “1 archive needs attention”, “Packing stopped”), a tally under it
once anything stopped or failed, then a row per archive with the shared glyphs: its name, and
“Waiting”, the percentage, “Saved in Downloads · verified” (“3 parts in Downloads” when split), the
failure's few words, or “Stopped”. Each row keeps its own control as an icon: Stop (×) while
waiting or packing, Try Again (↻) once failed or stopped, Show in Finder (folder) once packed;
each is named for its archive for VoiceOver and the pointer, and the real paths are in the help tag
and Copy Path. Four rows show, failures and the running one first; Show All opens a short scrolling
list. **Stop All** sits in the header while anything runs; **Done** at the foot once nothing does
(it returns a draft with unfinished rows to editing). Rises in and leaves as the batch panel does.

**Checking archives (#447).** File › **Verify Archive** and the title menu check the open archive's
saved file at once; File › **Verify Archives…** asks which ones first. Results use the batch panel's
form and corner (above an extraction, when both run), a row per archive: its name, then “Waiting”,
“Preparing…” or the percentage, then what was compared, in full:
- *Everything had a checksum:* the green check, “Every file matches its checksum” (“The data
  matches…” for one stream, “Every block…” for a disk image). Headline “No damage found”.
- *Read without errors, with nothing or not everything to compare* (TAR, ISO, a raw disk image): a
  quiet hollow check, “Read to the end; it has no checksums to compare”. Headline “Read without
  errors”. Green would say more than Stow knows.
- *Damaged:* the caution triangle and the file's name, or how many; the first names are in the help
  tag, up to twenty in Copy Error Details.
- *Not an archive, or packed with a method Stow can't read:* a hollow question mark. That's Stow's
  limit, not the archive's fault, so it isn't a caution and counts apart from failures.
- A skipped password, missing parts, and a file that changed meanwhile say so, with Try Again.

An archive with unsaved edits adds a line from the start: “Saved archive only — your unsaved changes
weren’t checked”. Nothing is saved or discarded for a check. Once something passed, one line under
the rows says checks find damage, and don't scan for malware or show who made an archive. The open
archive's result also goes to Archive Info, until it's saved, reloaded or checked again. The panel
moves as the batch panel does. ArcZip's own check wasn't compared natively for this.

**Results never cover a window's controls (#464).** Over an archive, in the Browser and in Glance,
the batch and verify panels rest 8 pt above the floating row and the unsaved-changes bar
(`BottomControlsHeight`); in the welcome they keep the 16 pt margin. Actions fanning out doesn't
move them. In a window too low for the whole panel its rows scroll, and the header with Stop All and
the footer with Clear Results stay in view.

**A split archive's parts count as one (#465).** Chosen, dropped or opened together, `name.7z.001`,
`.002`, … are one archive, read through the lowest part among them, so a list of results has one
row for it. Dropped on the welcome, `.001` opens as any archive does.

**Any part opens a RAR or `.z01` set (#502).** `Name.part3.rar`, `Name.r01` and `Name.z02` open the
window of `Name.part1.rar`, `Name.rar` and `Name.zip`: one window, one row in Recent, one saved
password. A part that isn't there is named in the failure. These archives can't be changed, and like
other split archives they offer no drag of the saved file. Moving the archive to the Trash after
extracting moves the parts that were read, all or none.

**Same names when adding files (#367).** The extraction conflict prompt's form, more specific
than ArcZip's (whose prompt sits behind its paywall). The title names what collides and where
(““README.md” is already in “Harbor Handoff.zip”.”, two names, or the first and a count). Every
choice says what it will actually do before anyone confirms:
- **One clash:** the two items side by side (*In the archive* 4 kB, 12 Nov · *Adding* 6 kB, today;
  a folder as “Folder with 3 items”), and one sentence each: Keep Both adds the new one as
  “README 2.md” (the exact name the import will use), Replace puts it in place of the one here, or,
  for a folder, removes it with everything in it.
- **Several:** a row per choice: *Keep Both* “Adds them as “README 2.md”, “Logo 2” and 2 more”;
  *Replace* says when replaced folders lose their contents.
- Both end on “You can undo either one. Nothing changes on disk until you save.” A folder
  replacement shows the folder symbol. Cancel · Replace · **Keep Both** (default).

ArcZip, checked natively 2026-11-21 with a real Finder drop onto an open archive: the
drop lights the whole window's edge in its accent, then the free version stops at a Pro paywall
(“Modify Existing Archive” requires ArcZip Pro), so its same-name prompt couldn't be observed.
Stow's prompt follows its own extraction conflict prompt.

**Signed JAR edits (#329).** The signature warning's form: caution yellow, and Cancel is the
default, so Return alone never writes an archive Java may refuse.

**Passwords (#324).** Saving and using are separate switches in Settings › Passwords, each with its
own footer: *Remember passwords in Keychain* (what is kept, and where) and *Unlock archives
automatically* (a saved password opens only the archive it was saved for; Pack uses one only when
it's chosen from *Use Saved Password*, or with a preset that uses it). Every open window shows the same saved passwords
(`SavedPasswords`): the list in Settings, that menu and a waiting password question follow at once
when one is saved, replaced or removed elsewhere. A saved password picked in the Pack window stays tied
to its entry until someone types over it. If the entry is removed, the field is emptied, a caution line
under it names the archive, and Pack waits for another password; this is checked again when Pack is
pressed and after the folder is chosen. A question for an archive whose password another window saves
answers itself, wherever it's asked (opening, unlocking, extracting, saving changes, a batch, Verify),
but only where Stow unlocks automatically and nothing has been typed yet. One the archive has already
refused isn't tried again. A window that has an archive open keeps using a password that was removed,
but only typing it again saves it again.
An archive keeps one entry when it changes, by saving edits for one, as long as its password stays the
same. Opening an archive never undoes what somebody did in Settings: if it refuses a password typed there,
or one with a name, that entry stays for packing and is no longer tried on this archive, and the password
that does open it is saved beside it.
Once a saved password is picked in the Pack window, the menu's title names it (*Saved Password: Northwind*),
because dots don't say which one it is and a preset may have picked it. Two with the same name are told apart by where
their archives are.

**Dragging the archive (#452).** The format badge is the archive, so dragging it drags the saved
file, as a title bar's proxy icon would: in Archive Info (Details with nothing selected, or the
title's menu) and in Glance's header. The Browser's own title bar has no proxy icon to drag, since
the archive's menu takes the system title's place. An open hand and a help tag are the only signs;
the badge looks the same with or without a file behind it. The drag shows Finder's icon and the
file's name. With changes pending a second, quieter line says “Without your unsaved changes”, in
view for the whole drag, and nothing is saved. It's always a copy. An archive opened inside
another, a sample and one part of a split archive offer no drag; a file that has moved or changed
on disk says so when someone tries.

**Folders open in the list (#450).** In the Browser's list and Glance's, a folder with something to
show has a chevron before its icon, turned down when open, and its items follow under its row. The
column is 16 pt and so is each level's indent, so a folder's chevron stands under its parent's
icon; every row keeps the column, as in Quick Look. Indents stop growing after twelve levels, to
leave names room. The chevron only opens and closes: it doesn't select the row, and a double-click
or Return still goes into the folder. Right opens the selected folders and then steps to the first
item; Left closes them, or goes to the folder a row is in. All of it is at once, never animated.
Closing a folder over a selected item takes that item out of the selection; if nothing else was
selected, the folder is. Search results, Icons, Columns and an installer window's layout have no
chevrons, since they aren't trees; coming back to the list finds the same folders open. What's open
belongs to the window and the archive, and Browser and Glance show the same.

**Sorting the list.** The headers are the system's own, with its arrow: a click on Name, Size, Kind or
Modified sorts by it, a second one turns the order round. Size and Modified start with the biggest and
the newest, as in Finder. Folders come first either way, with what's open under them, and items that
tie go by name. Glance's list has no headers and no room for them; it follows the same order, and
**View › Sort By** changes it there and from the keyboard (dimmed while no list shows). Search results
keep the best match first until a column is picked. Icons and columns stay in name order: they show
no size, kind or date to sort by. The rows change places at once, never animated; the selection stays
and stays in sight. The next archive opens in the order last chosen. It isn't a setting, since the
headers are always there to change it.

**An archive that goes away.** Renamed or moved while it's open, the archive keeps its window: the title and
the path follow without a word, and the folder, selection and unsaved changes stay. When its file is
gone (deleted, in the Trash, or on a disk that was ejected), the bar at the window's foot says
“Harbor.zip” is no longer there, and what to do about it, in the place and form of the
changed-on-disk bar. What was read stays on show. The bar has no button and needs none: it goes by itself
once the file or its disk is back. Saving waits meanwhile, so nothing unsaved is lost.

**An archive that another app changes.** With nothing unsaved, the window shows the new files by itself, as
Finder and Preview do: no notice, no question, no animation. The folder on show, the folders open in the
list, the selection and the order stay, and so do the files on screen when others come in above them; a
folder that went gives way to the nearest one above it. Stow waits until the other app is done writing, and
until nobody is in the middle of something that new files would take away: a search, a name being edited, an
archive inside this one, Quick Look, a drag or a running step. Files open in another app stay open there.

The changed-on-disk bar is for what somebody has to decide. With unsaved changes it's Reload · **Save a
Copy…**, as before. Changes that were undone but can still come back keep it too, with Reload alone. When the
new file is locked, damaged, empty or no archive, the old files stay on show and the bar says why (Glance has no room
for that, so its help tag does); it goes by itself once there's something to read again, and Reload asks for
the password.

**Quick Look folders (#369).** Every row has a disclosure column, so files and folders at one depth
line up; a folder that can open shows Finder's chevron, turned down when open, at once. Past the
display budget the last line says “Plus 1,204 more not listed here. Open in Stow to see everything.”
A lone top folder is open from the start, and so is a lone folder inside it: a zipped folder or a disk image
would otherwise be a preview of one line. An archive with nothing in it says so, in the window's words.
Where Stow is the app for the file, macOS puts *Open with Stow* above the preview, so the header has no *Open in
Stow* then: two buttons that do the same are one too many (user's remark, 2026-12-29). For most archives macOS's
button says *Uncompress* or *Mount*, and ours stays.

**Editing in another app (#449).** *Edit in Another App ▸* sits under *Open* in a file's menu, laid out as
Finder's Open With: the usual editor first, the others by name, then *Other…*. The Edit menu has the plain
command, for the usual editor. Nothing in Stow changes until the other app saves; then the entry updates in
place and the unsaved-changes bar counts it, with no message, no sheet and no change of selection.

- A save that would replace something it wasn't made from asks on the archive's window, laid out as the prompt
  for adding files: Cancel · Replace · **Keep Both**, with both versions' sizes and dates. With the entry gone
  it's Cancel · **Add Back**. It never brings Stow in front of the editor.
- What nobody has decided waits in a 44 pt bar over the unsaved-changes one, one file at a time: the file, what's
  the matter, a ⋯ menu with *Export…* and *Discard*, and one plain button (*Review…*, *Add Changes* or *Try
  Again*). Save stays the only prominent button there.
- A file the other app saved under a new name (Save As…, another format) waits in the same bar, after the edits,
  and its button is *Export…*. Stow never adds it to the archive by itself.
- Closing asks once: *Discard* · Cancel · **Keep**. Kept edits, and those a crash left, come up in the
  *Recovered Edits* window, only while someone is at one of Stow's windows, and once. Its rows have the bar's
  ⋯ and one button: *Open Archive*, or *Export…* when the archive is gone or the file is a new one. After that *File ›
  Recovered Edits…* has them, and the item is there only while there are some.

**Reporting a problem (#455).** *Report…* sits beside Copy Details on every failure, small and
borderless, before the code; a failed row has *Report a Problem…* in its context menu, and so has
Help. It opens a window of its own, never a sheet or a step in the failure: the failure, its archive
and any unsaved edits stay exactly as they were, also when the window closes. An app-modal prompt,
shown when Stow has no window, leaves the button out, since nothing else could be used beside it.

- The report itself is the window: monospaced, selectable, all of it in view, in English for whoever
  reads the issue. What's on screen is to the letter what Copy, Save… and Copy and Open GitHub give
  out. One sentence above says it names no files and stays on this Mac.
- A menu picks the failure, newest first (“Extracting files · EXT-120 · Today at 14:02”), with *Not in
  this list* for anything else; then only the versions are left. Under it, how long Stow keeps them,
  and Clear. With none recorded, both are gone.
- *Copy and Open GitHub* is the default. A caption says issues are public. The page never gets the
  report by itself; people paste it.
- What a report may hold is in [ERROR-CODES.md](ERROR-CODES.md#problem-reports). Add a field only as
  a number or from a closed list.

## Color

- **Accent — Amber** `#D97B2B` (light) / `#B85E1C` (dark). Warm, like kraft paper and parcel tape;
  stands apart from the sea of blue utilities. Used sparingly: primary button, selection tint,
  and the drop target. No permanent all-clear badge is shown for archive metadata checks.
  Dark mode's amber is deep so that white words on an accent fill reach 4.5 : 1 (the earlier
  `#F0954A` gave 2.3). Accent **words and symbols** use `.accentText`, which moves the accent's
  lightness until it reads at 4.5 : 1: lighter on a dark panel (amber becomes about `#DF772B`),
  deeper on a light one (about `#A65D1E`, #497); fills and rings use `.tint`. macOS uses Stow's
  amber only when the system accent is Multicolor; otherwise both follow the person's own accent.
  The Quick Look extension has no asset catalog and always shows amber, so `ArchivePreview.amber`
  writes the same values out (Increase Contrast included); `QuickLookAccentTests` keeps them equal.
- **Selection** looks the same in every view (#497): icons, columns, the draft and an installer's
  window use `.selectionFill` and `.selectionText`, the colors the system's lists use. That is a
  deeper accent while the window is active and a neutral grey once another window is in front.
- **Secondary words on a solid surface inside glass** (Details, the Tray's list, the path) use
  `.secondaryText`. `.secondary` is drawn there as if on the glass itself, 2.9 : 1 instead of 3.9 (#497).
- Everything else is system semantic color (`.primary`, `.secondary`, `.separator`, materials).
- Status: completed = system green, caution = system yellow, blocked = system red. Always paired with an
  icon and words — never color alone.

## Type

System font (SF Pro), Dynamic sizes via text styles. Hierarchy is weight + size together.

| Role | Style |
| --- | --- |
| Archive title on card | `.title3`, semibold |
| Section headers | `.subheadline`, semibold, secondary |
| Row title | `.body` |
| Metadata | `.callout` / `.caption`, secondary, **monospaced digits** for sizes & counts |
| Pack sentence | `.title2`, regular; tokens semibold in accent, each with a small pull-down chevron so it reads as a menu |

Numbers that change (counts, sizes, progress) use `liveNumber()`: `.monospacedDigit()` so they
don't jitter, and a cross-fade (`.contentTransition(.opacity)`). Not `.numericText()`: its rolling
digits are drawn again at every frame's scale, and one roll of the new archive's subtitle left
nearly 30 MB of glyphs in CoreGraphics' cache (#441).

## Space & shape

- 4-pt grid. Spacing tokens: 4, 8, 12, 16, 24, 32.
- Corner radii are **concentric**: a window-level panel 16, cards inside 12, chips inside 8.
- A surface in a window corner takes the window's radius less its inset: the Browser's Details is
  18 pt at an 8 pt inset (`Radius.windowPanel`). Floating capsules are 38 pt (radius 19) at the
  same inset. Consistent means concentric, not one number (#242).
- Separation by spacing and subtle fills first; hairline separators only where lists need them.

## Motion

Values from Apple's fluid-interface guidance and Emil Kowalski's design-engineering rules
(see `.claude/skills/apple-design`, `.claude/skills/emil-design-eng`).

| Moment | Motion | Value |
| --- | --- | --- |
| Actions region appears or goes (full window and Glance) | Eases out of the archive capsule beside it: from 14 pt to the right, scale 0.94 → 1 from its trailing edge + opacity; back 6 pt with scale 0.97, quicker (`AnyTransition.emerge`). The capsule never moves; Extract All's accent fades across. **None** for arrow keys, ⌘A and Esc | `appear` in, `exit` out; accent `status` 200 ms |
| Actions content changes on selection | **None** (frequent) — numbers cross-fade (`liveNumber()`) | — |
| Floating chrome leaves (Actions, pack capsule, batch panel, separate-pack panel) | Ease-out fade with a smaller drop — faster than it came | 180 ms |
| A step finishes or fails on its own | Ease-out, never a spring (nobody touched it) | 200 ms |
| A step has started but measured nothing yet | A quarter arc turns in the progress ring; it stands still under Reduce Motion | 1 turn/s, linear |
| Actions shown/hidden or its stack opened/closed by a key (arrows, ⌘A, Esc) | **None** | — |
| Actions stack fans out (pointer rests 140 ms on it, or its edges clicked) | Spring: each action rises out of its edge: it starts at the edge's top and width, behind the front button, and grows to full width on its way up while the edge travels with it and its tint fades off, so the edge becomes the button (its glass follows the rise rather than materializing). Folding sinks it back into the edge the same way; it's removed only once hidden there. Folds back with an ease-out 450 ms after the pointer leaves (ArcZip lingers 0.5–1 s; it also opens at once, which flashes on every pass, so Stow waits 140 ms). Choosing an action or a new selection folds it at once, unanimated. Fade only under Reduce Motion | `response 0.32, damping 1.0` in, 180 ms out |
| Drop target on drag-over | Spring scale 1.0 → 1.015, accent tint fades in; on Welcome, Open and Create Archive fade to 35 % in place (nothing moves) so the drop is the one ask | `response 0.25, damping 0.9` |
| Tray rows a drop (or Add Files…) brought in, new or already there | Accent ring and faint tint **at once**; fade out after 1.2 s; scrolled into view if below the fold (no scroll animation under Reduce Motion) | fade `Motion.status` 200 ms |
| Details goes from one file to the next | **No animation**, and nothing in between: the last file's preview stays until the next is read (up to 250 ms; after that its icon and a spinner, in the same height), and one looked at before is there in the same frame. The page's height is worked out with its words, so nothing under it moves twice | — |
| Hover preview | 450 ms delay for the first; **instant & unanimated** for neighbours while one is open; closes instantly | 140 ms fade |
| Tray panel show/hide, including an outside click or app switch hiding it | Same edge in, same edge out: scale 0.96 → 1 from the menu bar + opacity (`Motion.presence`). Hiding on an outside click uses the same quick exit: the click has already reached what it was aimed at, and the Tray only gets out of its way | `appear` in, `exit` out; **none** for ⌥⌘T and Esc |
| Keep Tray Open toggled | The pin's symbol swaps with the system replace effect, its accent ring fades in or out, and the note under it drops 4 pt into place (scale 0.96 → 1 from its top-trailing corner) and fades out 2 s later. **None** when Space toggled it (the note still shows, unanimated); under Reduce Motion the symbol swaps at once and the ring and note only fade | `status` 200 ms in, `exit` 180 ms out |
| Files dragged in another app (#180) | Nothing comes out at the start, and nothing comes out for a drag passing by. The menu-bar icon becomes `tray.and.arrow.down`; over the icon it highlights. **Dropped on the icon**, the files go into the Tray without bringing it out, and the icon shows `tray.full` for 1 s. **Held over the icon** for the system's spring-loading delay (0.5 s unless set, kept to 0.2–1.5 s, as Finder opens a folder), the Tray comes out (under the icon, or where it was put), stays for the rest of the drag and goes back 0.8 s after the drag ends if nothing was dropped. There is no hint or approach zone, and without a visible icon a drag leaves the Tray alone: ArcZip's wide zone, a 64 pt area around the icon and Stow's earlier screen-edge hint (160 pt in, as tall as the Tray) all caught drags only passing by on a laptop screen. ArcZip's Box: no reveal at drag start; opens at once ~150–165 pt under its icon, about its own width; stays while dragging; gone within ~3 s of a drag with no drop | Symbol swaps, no motion; the Tray uses its own show/hide |
| Password card in Glance appears / goes | A click: scale 0.96 → 1 + opacity, dimming fades in; it eases out. Asked again after a wrong password: fade only. **None** when a key (Return, Esc, Space) caused it | `appear` in, `exit` out |
| Preparing-a-preview capsule appears / goes (after 0.4 s) | Ease-out fade with a 4 pt drop and scale 0.96 → 1 from its top; fades out. Its ring as Actions' | `status` in, `exit` out |
| An archive's opening card (Browser, Glance) | A Liquid Glass card over the files' column: the format badge, the name, what's being read (“Reading the disk image…”, then “Preparing the installer window…” for a laid-out image; the words swap with a blur) and a soft accent band crossing its track, linear, 1.6 s a pass (resting mid-track under Reduce Motion), as ArcZip's opening card has. Waits 0.4 s, then settles in: 4 pt drop, scale 0.96 → 1 + opacity. The title bar and Details' column are already in place, so the window keeps its shape | `status` in; band linear |
| The archive arrives after the card was seen | The window's first frame keeps the same card over the files, laid out but hidden; after 60 ms the card steps back (scale 0.97) and fades, and 60 ms later the files fade in (fade only: the list and columns are AppKit tables, which mustn't be scaled), about 300 ms in all. Glance's window controls stay put. An archive that arrives before the card shows appears at once | `exit` card, `status` files |
| The panel for what runs behind Finder (#419) | After 0.5 s, rises 12 pt with scale 0.96 → 1 from its bottom edge + opacity; fades out with a 6 pt drop. A row of a second request fades in as the panel grows upwards. A question hides it at once, unanimated. The track fills linearly over 200 ms between 7-Zip's numbers. Under Reduce Motion the panel only fades, rows come and go without moving it, and the track jumps | `status` in, `exit` out |
| Glance opens (click, Finder) | The system's own window opening, as the full window's, with everything inside laid out and at rest. Stow doesn't fade or scale it: that flashed a kept window up before it faded in, and made the header jump (2026-12-25). Closing is instant | the system's |
| Glance via ⌥⌘G, Esc, Glance ↔ full window by keyboard | **None** | — |
| Pack sentence token change | Blur-crossfade of the token text (the chevron stays put) | 180 ms |
| Pack password check rows (re-enter, mismatch) appear or go | Ease-out fade, never a spring; **none** when typed | 200 ms |
| Pack part-size editor (Custom…) | The system popover, out of the control that was clicked: the sentence's last words, the Split archives menu, Settings › Packing. Nothing changes until Use | system |
| Exclusion rule editor | The same popover, out of Add Rule… or the rule's pencil. Nothing changes until Add or Save | system |
| “Changes” appears beside the preset, or goes | Fade; **none** when a key made the change | `status` 200 ms |
| New Preset / Edit Preset | The system sheet, over the Pack sheet or Settings | system |
| More Options opened on a short screen | Once the section has opened, the middle scrolls its heading to the top so the opened rows are in view; **none** (a jump) when a key opened it or under Reduce Motion | `response 0.32, damping 1.0` |
| Details' disclosures (More Archive Information) and the notices card open or close | Ease-out, never a spring; **none** when a key (Space) toggled it | `status` 200 ms |
| The password control changes state (locked → checking → open) | Ease-out as a check finishes; the symbol swap cross-fades under Reduce Motion; **none** when Return started the check or Esc cancelled it | `status` 200 ms |
| Folder access wasn't saved: the card comes and goes | Fade; **none** when dismissed from the keyboard | `exit` 180 ms |
| Welcome and Browser windows replace each other (an archive opens or closes) | The system's own window opening and closing; **none** when a key press switched them | — |
| View-mode switch, keyboard nav, search filtering, folders opening in the list | **No animation** | — |
| Button press | System controls handle it | — |

Reduced Motion: springs become 150 ms opacity fades (exits 100 ms); nothing translates or scales.
Glass that morphs from one shape into another (Actions' front button into its progress capsule)
cross-fades instead, the lock's symbol swap cross-fades, Search opens at once, the password card
and the preparing-a-preview capsule only fade, and the preparing ring stands still.
Reduced Transparency: Stow's glass and materials fall back to the solid window background with a
hairline edge (`accessibleGlass`); Glance is solid whatever material Settings chose. System glass
buttons do this themselves.
Increase Contrast: the floating capsules, Details, notices and the Tray take a visible border, the
accent pill is outlined, metadata steps up from tertiary to secondary, and the accent deepens to
`#A8551C` in light and dark, so white words on it reach 5.3 : 1 (4.5 : 1 needed; the usual light
amber gives 3.1). Accent words in dark mode lift to 7 : 1.
Design snapshots force Stow's side of all three with `-StowReduceMotion YES`,
`-StowReduceTransparency YES` and `-StowIncreaseContrast YES` (#104): views read Reduce Motion as
`\.reducesMotion`, models and controllers as `DisplayPreferences.reducesMotionNow`, never the system
value directly. What AppKit draws only follows the real setting: system controls, the accent's
high-contrast variant, the system's window opening and closing (Glance → full window by click, Welcome ↔
Browser). `-StowBurst <transition>` (`scripts/motion-bursts.sh`) records a
transition frame by frame, by click and as after a key press, for review.

## Signature details

- **Compact archive identity** in the Browser's title/navigation region. Detailed file counts,
  packed → unpacked sizes and compression facts have one home in Archive Info. Keep encryption
  and relevant archive notices directly discoverable. Full Browser Details stays visible; Glance provides the
  optional compact experience. The exact home of Archive Info remains Claude Code's decision.
- **Archive findings** describe the specific scope and consequence. Their text distinguishes a
  listing-time protection planned for extraction from a completed extraction audit. Ordinary
  notes are available in Archive Info; normal state does not promote a separate Checkup feature.
  Findings that need attention show as one tinted card above the files (Browser and Glance), aligned
  with the navigation capsule: the most important finding's glyph and title, “+N more”, and a native
  disclosure that gives its consequence and then the others. Cautions use the system's multicolour
  warning triangle; planned or completed handling uses the blue half shield. Quick Look shows the same
  card's first finding with its consequence under it. A normal archive shows no card and no line.
- **Folder access wasn't saved** (#253) is the quietest card of that family, above the findings
  card in Browser and Glance: same shape, inset and callout size, but a neutral tint (no severity
  colour, since nothing is wrong with the archive), a secondary `folder.badge.questionmark`, the
  title with its one-sentence consequence always shown under it, and Copy Details with the code
  under the words. A small × at the title's line dismisses it (it fades out), instead of a button
  that would outweigh the findings card. It never takes focus or blocks the files.
- **Pack sentence** shows a live report underneath of what it will do. When the archive is split it
  leads with what comes out: about how many parts, their numbered names ("Harbor.zip.001 – .003"),
  each part's limit, and that opening it needs every part and an app that joins them. A caution
  (the recipient may not be able to open it) comes before even that. Then what changes on the way:
  names adjusted for Windows (with Review names right under that line), Mac-only files left out (or
  kept, when More Options kept them), links left out; then what's simply true of the format.
  "All names work there" is good news, so it stays, but last: never above a change (#153).
  **What people's own rules left out** (#446) sits right after the names: "5 items left out by your
  rules", the three busiest rules with their counts, and **Review items**, which lists every path under
  its rule. When the rules leave nothing, a caution leads instead, says where to turn them off or change
  them, and Pack is unavailable. Rules that can't be read are a caution too: nothing is left out, and it
  isn't silent. **Leave out items that match your rules** in More Options turns them off for this archive
  only, like the other choices Reset puts back; it's there only when there are rules.
  A ZIP or 7Z can also be split **in N equal parts** (#322): **Number of Parts…** sits under
  Custom… in the sentence's split menu and the Split archives menu, and opens an editor built
  like the part-size one (a number field with a stepper, one status line naming about how big
  each part comes out and the part names, Cancel and Use). The parts are cut once the archive
  is made, so the report says "Comes out in 5 parts … nearly equal in size", not "about"; an
  archive too small for 1 KB parts says "Too small for 10 parts" with the likely count. A count
  and a part size replace each other; the count is per job and never a Settings default. The footer says the size as an estimate in words ("About 27.3 MB in 3 parts"), beside
  Cancel and Pack, where it stays in view however far the middle scrolls. **More Options** is a full-strength heading
  that lists its current settings while closed, under the title and lined up with it, each fact
  whole and never cut off: compression, a planned check while it's on, then every choice changed
  from the purpose, last and marked with the same amber pencil as the open rows, with **Reset These
  Options** straight after them. A planned check has a hollow dotted check ("Will verify archive
  contents"); the filled check and "contents verified" belong to the finished pack only. Inside, hairlines divide a few groups: what comes
  out (compression, parts, verify, a ZIP's comment), a disk image's layout, what the password covers, what a Mac
  adds, CPU threads: one number field with its reach beside it (“of 8”), a caption on why you'd
  lower it, and that it's a ceiling some formats stay under in its tooltip; a value out of reach is
  corrected by a footer line that names the setting, since More Options may be closed. A purpose's own defaults are checkboxes showing what will happen; one changed
  from the purpose says so under it. While something differs, Reset also closes the open section,
  under its last row, with its reach in words: the purpose's usual choices, for this archive only;
  compression stays as set and Settings don't change. Nothing to reset, no Reset. A ZIP's **Comment** was
  under the sentence until #572, with the keyboard in it as the window opened. Few archives have one, so it's
  among the options now, “With a comment” says so while they're closed, and **Save as** has the keyboard, its
  name selected. Choices a format can't offer say why in plain words instead of only in a
  tooltip; a choice that can't apply at all (Encrypt file names without a password) isn't shown.
  **Custom…** opens one part-size editor in a popover from whatever was clicked, with the part
  count and part names for these items as people type. When the screen is short, only the middle of the sheet scrolls (its
  cut-off edge fades) and the name, Cancel and Pack stay put.
- **Empty states** teach: the welcome window *is* a drop target and says what dropping does.
  It is a **window of its own**, fixed and compact (640 × 600) like most welcome windows: it can't
  be resized or zoomed. The drop zone sits on top, Recent below; with no history the drop zone is
  the whole window. Opening an archive brings up the Browser window (or Glance, when that's the window
  used last) at its last size and place and closes the welcome; the Close Archive command brings the welcome back. Closing the Browser window
  with the traffic light or ⌘W ends that archive session and leaves Stow running without a window;
  reopening Stow from the Dock shows Welcome. Only one of them is open at a time.
- **Welcome's actions** (#291) sit inside the drop zone, under what dropping does: **Open
  Archive…** and **Create Archive** side by side at one width, Create the prominent glass button
  on the trailing side, as a Mac pair puts its primary. Both reach the same routes as ⌘O and ⌘N
  (`AppState.beginNewArchive()` for Create; a repeated click focuses the one draft). Their tooltips
  name the shortcut. With keyboard navigation on, the window starts on Create. **Settings** belongs
  to the app, not to what's dropped, so it is an icon-only gear in the top-trailing corner that
  mirrors the traffic lights: their vertical centre, and the close button's leading inset as the
  gear glyph's trailing inset (measured from the window's own close button, so it follows the
  system's metrics). Its glyph is a traffic light's size (14 pt, medium weight to carry the
  filled lights' weight); it is secondary and borderless, with a faint 22 pt hover circle; under
  Increase Contrast it is full strength with a hairline ring of that circle. Its accessibility name is "Settings…" and its
  tooltip names ⌘,. The actions keep their words: they are the primary choices. A short window
  drops the format chips first, then the icon; the two actions always stay. The sample is not on
  Welcome. *Supersedes* the earlier Open Archive… / Try the Sample pair and its prominent sample
  button, and the first #299 draft's bottom-leading "⚙ Settings…" footer (user feedback: the
  corner suits it, and a text label there felt uncoordinated).
- **The sample** (#292) is a web download, so it lives with the app's web pages: **Help ›
  Download Sample Archive** beside **Sample Credits and Licenses**, and the same button in Welcome
  to Stow with a caption that says the browser saves it and the ZIP is then opened normally. No
  ellipsis (nothing is asked before the browser takes over), no shortcut, no in-app progress or
  error: the browser shows both. It left the File menu, which holds commands that act here.
- **Release notes** (#330) are a web page too: **Help › Release Notes**, under Welcome to Stow,
  opens the GitHub release page of the version that is running (a build that was never published
  opens the list of releases). No ellipsis and no shortcut, and nothing appears after an update:
  the notes are there when someone looks for them.

- **Double-click in Finder extracts** (#328) is a switch on Settings › Extraction, off by default,
  in its own group under Extract All's choices. It changes what a double-click does everywhere in
  Finder, so its footer carries the ways back to browsing (hold Shift as you open, or Open in
  Stow), the formats that always open, and what happens to the original. It never asks anything
  after extracting: Ask each time keeps the archive. No window and no activation; the result is
  selected in Finder, as Extract Here does. macOS activates Stow for every open before saying what
  it's for, raising its front window, so a quick extraction puts Stow's windows back under whatever
  covered them and makes Finder active again at once (#413), also when the open had to start Stow
  (#421). The window may show for about a tenth of a second. A question it has to ask (a password, a
  conflict, folder access, a failure) still brings Stow forward.
- **Progress for what runs behind Finder** (#419): Extract Here, Extract To…, a quick extraction,
  Quick Compress and the Tray's Extract show no window, so after half a second a small glass panel
  comes up in the bottom trailing corner of the screen being pointed at, clear of the Dock. One row
  per request, in the batch panel's width: the format badge, the name, the opening card's track
  filled to the share that's done, “Extracting…”, “Extracting 2 of 5” or “Compressing…” with the
  percentage, and Stop (×). The track sweeps while nothing can be measured: while the archive is
  read, and at the end, while the files are put in place. Several archives of one request fill one
  track, each counting the same. Four rows show, then “and 2 more”. Stop ends the whole request,
  says “Stopping…” until the unfinished files are cleaned up, and keeps the archives that were
  already extracted. The panel never takes the keyboard and never brings Stow forward, not even
  for a click on Stop; a question puts its request's row away at once. It goes when the work ends,
  as Finder selects the result; a failure says so in the usual prompt. Finder's own progress bar
  was the other candidate: it needs an item to draw on, and Stow has none in the folder until the
  engine is done.

- **Extract Next** (#568), in the context menu of an archive that waits, puts it ahead of the others that wait.
  What runs already goes on.
- **A name for several files** (#566): the start they clearly share, “Project” for Project-01 and Project-02,
  otherwise “Archive”. It's a suggestion in the name field, like the name of a single file.
- **A batch's own folder** (#326): the panel that asks where several archives go has one
  checkbox under the browser, **Collect them in a new folder**, with a line of secondary text saying
  what it makes. On, a new “Extracted Archives” folder (numbered when the name is taken) is made in
  the chosen folder, and each archive keeps its own place inside it: archives never mix, unlike
  ArcZip, which pours them together. The checkbox remembers its last state; it is absent for one
  archive. A folder that ends up empty (everything failed or was cancelled) is removed again.

## Website (`website/index.html`, 2026-12-22)

- **Quiet, so the app is what you notice.** One warm near-white (near-black in dark), hairlines instead of
  filled boxes, and headings at weight 500. Only the first headline is large. This replaces the amber tile,
  highlighted words and pastel panels of 2026-12-21.
- **Amber is for what you can press.** The filled button is Download, once at the top and once at the end;
  elsewhere amber is a link, a word you can change, or the current choice. Inside captures it is Stow's own.
- **The page is the four questions.** They stand near the top as links, and each leads to its chapter:
  the question in quiet grey, the answer in ink.
- **Real captures do the explaining.** They stand on a pale panel, never on color. What's next? swaps real
  windows as you pick a selection. Captures are 1000, 900 or 800 pt wide; scale them so title bars and bottom
  buttons line up when they swap. Retake them with `scripts/website-shots.sh` and keep their sizes.
- **The squirrel appears once,** small, sitting on the footer line as a sign-off. It is the icon's own path
  (`Design/AppIcon.svg`), never redrawn. Nothing moves in on load or on scroll.
- **Sections size themselves from the page column, not the window.** beastry.app shows this page beside a
  side rail, so inside `<main>` use `cqi` and `@container page`; only the nav, `.wrap` and footer use `@media`.
- The page is public in one place, <https://beastry.app/stow/>. The front page on GitHub Pages only leads there.
- The documentation pages take the same colors and heading weights from `scripts/build-site.py`.
- The picture links unfurl into is `Design/SocialCard.html`; its header has the command that retakes it.

## README (`README.md`, 2026-12-26)

- **The website's quiet, within GitHub's limits.** One column, short text, and lists that open with a few bold words.
  GitHub draws borders and stripes around every table cell, so pictures and prose never go in tables.
- **Two pictures, both as wide as the text:** the main window, then Quick Look, Glance and the Tray at one height.
  They are real captures on a translucent panel, made with `Design/ReadmePictures.html` in light and dark.
  Remake them when `scripts/website-shots.sh` retakes one of their captures.
- **The four questions are headings,** and the Pack sentence is quoted as text, so it reads on a phone too.

## Not doing (on purpose)

- No toolbar full of icons. Primary action (Extract) is prominent; the rest live in Actions and menus.
- No splash, no onboarding carousel.
- No animated keyboard navigation, no bouncing on menus.
