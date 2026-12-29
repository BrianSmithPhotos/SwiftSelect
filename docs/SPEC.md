# SwiftSelect (Swift) — Feature Spec

Self-contained product spec. This describes *what* the app should do, adapted from a working
Python/PySide6 sibling project's completed feature set — not a line-by-line port. Swift-specific
architecture lives in `ARCHITECTURE.md`.

## Purpose

A macOS app for ingesting photos from an SD card: browse, edit EXIF/IPTC/XMP metadata, get
AI-assisted description/keyword suggestions, enrich GPS from a Google Timeline export, rename
deterministically, and copy files into local storage.

## Core working assumptions

- **Non-destructive SD card workflow.** Files are copied off the card, never deleted from it
  automatically. "Skip" hides a file from the current session view; it never deletes anything.
- **Trash, not delete.** Any user-initiated file removal goes through the system Trash (or an
  equivalent recoverable API), never a permanent delete.
- **Copy verification.** After copying a file to its destination, verify size + a strong checksum
  (SHA-256) before treating the source as safely handled.

## 1. Source browsing

- Folder tree + thumbnail grid for a source directory (SD card or any folder).
- Supported file types: `.jpg`, `.jpeg`, plus at least one RAW format (the reference app used
  Olympus/OM System `.orf`; pick based on whatever camera the Swift app's user actually shoots).
  Olympus bodies also write `.ori`: the same RAW format under a second extension, holding the
  un-composited original kept beside a hi-res or composite frame. It counts as a RAW, not a sidecar
  — missing it would leave those originals on the card when their frame is moved. Fujifilm `.raf`
  and Panasonic `.rw2` (Lumix S9) are browsed and developed too. A Lumix burst or bracket groups by the camera's `SequenceNumber`,
  on the Mac through exiftool and on the iPad through `OlympusMakerNoteReader`, which reads it
  from the JPEG and from the JPEG embedded in the `.rw2`. On the Mac a Lumix JPEG gets a look: the token is the
  filter's name (Expressive, Retro...), else a custom style's own title
  (the LUT then moves into the look; a factory `MY PHOTO STYLE n` name does not count), else the
  Real Time LUT's file name (`DualLUT` for two stacked, which the look then lists), else a saved custom style's name, else the photo style unless it is
  Standard, and the strip and `Instructions` add the base style under a LUT or custom style plus
  every dialled setting (contrast, highlights, shadows, saturation, hue, sharpness, noise
  reduction, grain, and the white balance mode and shift when it is not plain Auto). The `.rw2` gets none of it: the camera applies the look to the JPEG only.
  The iPad reads the token only (`PanasonicLookReader`, straight from the JPEG's bytes, checked
  against exiftool on real frames): it is shown as Look in the Camera section and goes into the
  filename, keywords and description as on the Mac. The strip and `Instructions` are added by the
  Mac import. Fujifilm frames group by the timestamp gap alone.
- Videos (`.MOV`, `.MP4`) are browsed in the same grid, with the same Skip — see §9 for everything
  that differs about them.
- Thumbnails and full preview load off the main thread; RAW files fall back to the embedded
  preview JPEG (extracted via `exiftool -b -PreviewImage`) when no faster path exists.
- **Capture-set grouping**: one set per press of the shutter, where a burst, a bracket, an in-camera
  composite or a whole interval/timelapse run counts as one press. A "Stacked" view mode shows one
  representative tile per group instead of every member.
  - Files sharing a filename stem (a JPEG, its RAW, an unfiltered `.ORI`, and any RAW-developed
    derivative) are one *frame* and are never split apart. Grouping then runs over frames in
    capture order.
  - **The timestamp alone cannot do this.** The OM-3 writes `DateTimeOriginal` in whole seconds and
    no `SubSecTimeOriginal`, so on a real card gaps within one capture (up to 7s across a focus
    bracket of long exposures) and gaps between separate captures (down to 0s) overlap completely.
    No gap threshold can separate them; the camera's own maker-note signals have to break the tie.
  - Six checks decide whether a frame opens a new set, in order:
    1. Interval shooting is decided by its own counter and the gap gets no vote at all — a whole
       timelapse run is one capture set however far apart its frames are. The counter restarting,
       or a hand-shot frame beside an interval one, is where a run ends.
    2. An advancing shot counter (Olympus `DriveMode`) means "still the same sequence" and outranks
       the gap, which a focus bracket of long exposures needs (7s between frames on the test card).
    3. Otherwise a gap over 1s starts a new set.
    4. An in-camera focus-stacked composite joins the run it was built from, proven by its own
       source-frame count (`StackedImage` mode 9) matching that run's length.
    5. A shot counter that restarted, started or ended is a sequence boundary.
    6. A render the run already opened with is the bracket starting over. A rendering bracket is
       invisible to the counter (the camera calls every frame of it a plain single shot), so the
       differing art filter / picture mode / exposure compensation is all that holds it together —
       and two presses of an art bracket a second apart write the same sequence of renders twice,
       where only the repeat of the run's *first* render shows the seam. With a run of one this is
       also the plain case: two singles rendered identically in the same second are two presses.
     A run held together this way (every render known, not all the same) marks every frame after
     the first as a bracket follower (`PhotoAsset.isBracketFollower`). OM-3 firmware 1.1 records
     the first frame's tone curve in every frame of an Art Bracket, though each is rendered with
     its own (proven by JPEG luminance; reported to OM System 2026-12-03, and accepted and
     escalated by them as of 2026-12-10), and no tag marks a frame's position. So a follower's
     look drops the recorded curve: the strip draws none and says "not recorded", and
     Instructions leaves it out. Import from the iPad does not group, so followers imported that
     way still carry the first frame's curve.
  - The interval counter is Olympus CameraSettings **`0x0605`**, which exiftool has no name for and
    suppresses without `-u`. It reads `0 0` off the timer and `<constant> <index>` on it. It is the
    only signal a timelapse leaves: `DriveMode` is byte-identical between an interval frame and a
    hand-shot single, and the gap can't help because a timelapse interval is by definition longer
    than any burst.
  - Unknown never splits: any signal the platform can't read is simply absent. The iPad used to
    group **on the gap alone**, since ImageIO exposes no maker-note dictionary and iOS can't run
    exiftool; measured on a 553-frame test card that cost 39 frames against the Mac's grouping —
    all over-merges of back-to-back short bursts, never a split capture. (The same-second rule this
    replaced misgrouped 233 of those 553.) `OlympusMakerNoteReader` closes that gap by reading the
    five tags out of the file's own bytes. Each app wires it in for itself, and they are separate
    projects: the Mac's `SourceBrowserViewModel` uses it as a fill-in wherever exiftool didn't
    answer, and the iPad's `PhotoBrowserViewModel` uses it as the only reader there is. It matches
    exiftool tag for tag on every frame of the OM-3 test card; **still to be confirmed on the device
    itself**, where the open question is whether iPadOS hands the app the original card bytes rather
    than a transcoded copy.
  - **Manual merge** overrides all of the above: select two or more capture sets in the source grid
    and merge them into one (Mac right-click "Merge into One Capture Set", iPad Select mode's
    "Merge"), reversible with "Split Apart". For captures the camera left no counter behind for — a
    long hand-shot sequence, or an interval run on a body that stamps no interval index — where only
    the photographer knows the frames belong together. Persisted per source folder, keyed by file
    path (set ids are regenerated on every load), so it survives reopening the folder *and*
    regrouping: a frame joining a merged set later, such as a RAW developed after the merge, comes
    along with it. It also gives iPad a way back to a grouping its missing maker-note signals cost it.
  - Representative selection: prefer the first JPG/JPEG in filename order; else the first file.
    (Learned the hard way in the reference app: picking "largest file" biases toward heavily
    processed/filtered renders in in-camera bracket bursts — filename-order-first JPEG is a better
    proxy for "the plain render".)
- **Skip** removes a file (or a whole capture set) from the current session view only — persisted
  per source folder so a re-opened folder remembers what was skipped.
  - Skip state is recorded **per file**, and an individual frame can be skipped on its own from the
    filmstrip under the large preview (right-click on Mac, long-press on iPad). Skipping the whole
    set is simply the same action applied to every member.
  - A set with only some members skipped therefore appears in **both** filter views: the frames still
    in play under Active, the culled ones under Skipped. Both halves keep the group's identity, so
    culling one frame out of a focus bracket or a burst doesn't disturb the rest of the grid.
- **A review pass survives disconnecting the card.** The iPad case that drives this is a multi-day
  trip: connect the camera each evening, work through some of the day's shots, shoot more the next
  day, and only process when it suits. Nothing requires a Process & Move to make an evening's work
  stick. Skipped and processed state is remembered per source folder; staged descriptions, keywords
  and GPS are read back at folder load, not just when a photo is previewed, so reopening the card
  shows yesterday's work in place. Two marks on the tile say which is which — a blue speech bubble
  for described, a green check for processed — and "described" means exactly what a batch AI run
  treats as already done, so the grid and the run never disagree about what is left to do.
- Manual multi-select (cmd-click to toggle, shift-click for range) should act on the *full capture-group
  membership* of whatever's selected, not just the visibly selected representative tiles — otherwise
  bulk actions silently skip hidden group members (e.g. the RAW file behind a stacked JPEG).
- The large preview always follows the multi-selection. On Mac it shows the tile just clicked, since
  a modifier-click is still a click on a specific photo. On iPad, where Select mode makes a tap a
  toggle rather than a pick, it shows the selection's **earliest member in grid order**: picking the
  same tiles in any order previews the same photo, and extending a selection doesn't yank the preview
  away from what you were already looking at.
- A row of every member of the currently active selection (a capture set's members, or a single
  image) shows under the large preview. Clicking a thumbnail there swaps which member is shown
  large; cmd-clicking toggles a finer-grained "ring-selection" within that row (e.g. exclude the RAW
  file from a set before processing). This ring-selection is a second, narrower level of multi-select
  than the grid's — see §5 for how it feeds process/move.
- **Arrow keys** (Mac) step through whichever pane was last clicked, as a plain click on the
  neighbouring tile would: in the grid, left/right move one capture set and up/down one row; in the
  row under the preview, left/right move one member. They stop at the ends rather than wrapping, the
  grid and row scroll to keep the selected tile in view, and a text field keeps its own arrow keys.
  Shift/cmd-arrow are not handled.
- iPad shows the previewed file's **Title** — the live rename preview (§4), batch label included,
  not the current filename — above the preview. A set's JPEG and RAW look identical at preview size,
  and the filmstrip is otherwise guesswork.
- **Preview zoom** (the reference app had this as a slider; here it's pointer/touch-driven):
  - Mac: scroll wheel over the large preview zooms, anchored at the pointer — the image point under
    the cursor stays under the cursor. Trackpad pinch does the same thing.
  - iPad: pinch to zoom, drag to pan, double-tap to toggle between Fit and 300%.
  - Range is **Fit to 8x Fit**. Fit is the hard minimum: the preview can never be zoomed *out* past
    the whole frame, so anything not visible at Fit is genuinely not in the file.
  - Scrollers appear on each axis once the scaled image exceeds the pane. Dragging pans.
  - The current scale is **always** displayed ("Fit", "240%"), not just while zoomed. This is the
    point of the feature as much as inspection is: a zoomed-in preview and a differently-framed
    source file look identical, and §6's AI suggestions read from a *different file* than the
    preview shows, so an un-signposted zoom state makes a correct AI description look like a
    hallucination. Tapping/clicking the readout returns to Fit, as does ⌘0 (Mac) or a double-click/
    double-tap.
  - **Zoom and position persist across a selection change** (Mac): switching between a RAW and its
    developed JPEG, or between frames in a burst, is a comparison, so the next photo opens at the
    same scale showing the same part of the frame. The position is held as a fraction of the image,
    not in pixels, so it survives two previews of different sizes.
  - **Disabled while subject-isolation crop mode is on** (§6), on both Mac and iPad. That mode owns
    the drag gesture for drawing the crop rectangle (and, on iPad, tap-to-pick) and maps view
    coordinates to image pixels assuming an unzoomed `.fit` layout; supporting both would mean
    composing the zoom transform into that mapping for no real gain. Turning crop mode on resets the
    preview to Fit; the zoom control is inert (Mac) or hidden (iPad) until it's turned off again.
  - Zoom reads the same 2048px-cap decode the preview already loads, so past roughly 100% of that
    it is soft rather than more detailed. Re-decoding at a higher cap when zoomed in is deferred.
- **Camera-look visualiser** (⌘L, off by default). A translucent strip over the preview showing the
  in-camera creative settings as a graphic rather than as the sentence §3 writes to `Instructions`.
  Element groups 1 and 2 shipped 2026-08-10, groups 3 to 5 (tone curve, sliders, finish) on
  2026-08-11 — see the plan under "Ideas, not started". Only group 6 (provenance) is outstanding.
  - One hero graphic per look, which works because the colour-rendering modes are mutually
    exclusive: a twelve-spoke saturation disc for a Colour Profile, a 30-stop ring for Colour
    Creator, an 18-stop banded ring for Partial Color, a filter/tint circle for monochrome. A mode
    carrying no readings shows its name alone.
  - A RAW file shows "Neutral rendered RAW" rather than the look. The creative settings are the
    camera's JPEG rendering; the ORF carries the same maker-note bytes but isn't developed through
    them, so displaying them against it would claim something untrue about the file on screen. Same
    reasoning gates the `Instructions` write in §3.
  - The Colour Profile disc carries each spoke's value twice — as a radius from the zero circle and
    as that hue's saturation — because a hue slider *is* a saturation control for its band. Colour
    outside the figure is muted rather than dropped, so the shape reads as the balance actually
    dialled in against the whole wheel. Values interpolate in angle between the measured spoke
    centres rather than stepping twelve ways, since those centres are unevenly spaced.
  - The **tone curve** is the composite the frame was actually rendered with, drawn against the
    identity diagonal, with the values that produced it (Highlights, Midtones, Shadows, Contrast,
    zeros included) listed beneath it and on hover, because the shape alone does not say how it was
    reached. Contrast is folded in, and suppressed entirely when Gradation is not Normal, because the
    camera ignores it there. Gradation Auto draws nothing at all — it is scene-adaptive, so there is
    no curve to show. Every level plotted is measured; see "Ideas, not started" for the composition
    rules and `scripts/README.md` for the provenance.
  - Two of the hero graphics read *inward* rather than round, and both were arrived at by drawing
    them the obvious way first. The **Colour Creator** shows its cast as a concave-sided petal
    reaching in from the chosen hue, as deep as Vivid is strong and most saturated at its tip — the
    inverse of the camera's own ring, where saturation grows outward from a grey middle. Inverting it
    is what lets one wheel carry hue and amount without them fighting: the rim is already spent on
    hue, so the only axis left is inward. A ray at fixed length said where the cast was but never how
    much of it there was. An **untouched monochrome mode** gets the same annulus as everything else
    with lightness swept round it instead of hue, not a filled disc: with no filter and no tint there
    is nothing to letter over a disc, so it said only "grey". The disc returns the moment a filter or
    tint gives it something to carry.
  - Anchored to the **photo's** top-right corner, not the pane's, so it stays on the picture as the
    side panes are resized instead of drifting into the letterbox margin. See
    docs/ARCHITECTURE.md "Preview overlays and where the photo actually is" — the rectangle has to
    come from the scroll view, and cannot be recomputed from the SwiftUI container's size.

## 2. EXIF read and field mapping

- Read full metadata per file via `exiftool -j -G1 -a -s`.
- Map a defined subset to editable/display fields: title, description, keywords, camera make/model,
  lens type/model, aperture, shutter speed, focal length, focus distance, capture time (raw +
  display format), ISO, GPS lat/lon/altitude, and any in-camera filter/effect token the camera
  encodes (used later for auto-description rules and renaming).
- When reading more than one file (e.g. a card import), batch the reads into as few `exiftool`
  invocations as possible rather than spawning one process per file — see docs/ARCHITECTURE.md
  "exiftool integration" for the batching/fallback pattern.

## 3. Metadata write-back

- Idempotent keyword writes — re-saving must not duplicate existing keywords.
- Roll back cleanly if the underlying `exiftool` write fails partway.
- Save scopes: single file, a full capture set, or the current manual selection (propagates the
  same edited fields to every member of every selected capture set — see §5's `.manualSelection`
  scope, which this reuses).
- When saving a capture set, files sharing identical write values (the common case: same
  description/keywords/GPS across the set) should be written in one batched `exiftool` invocation
  instead of one per file — see docs/ARCHITECTURE.md "exiftool integration". Files needing a
  unique per-file value (e.g. a rename-derived title during process/move) can't be grouped and
  stay one invocation per file.
- Values with a non-ASCII character go to exiftool in a UTF-8 argfile (`-@ FILE`), not on argv,
  with only the paths left as arguments. `Process` encodes an argument with the Darwin file-system
  representation, which is canonically *decomposed*, so a precomposed "è" arrived as "e" plus a
  combining grave: the XMP half then held a different string that looked identical, and the IPTC IIM
  half, having no combining marks, stored a literal "?". Measured on a real photograph,
  "Soufrière" read back as "Soufrie?re". Paths stay on argv deliberately — there the decomposed form
  is the one APFS wants. A value containing a newline also stays on argv, because an argfile is
  line-delimited and a silently split argument is worse than a lost accent.
- Every write declares the legacy IIM block UTF-8 with `-IPTC:CodedCharacterSet=UTF8`, first in the
  argument list. exiftool otherwise encodes IIM as cp1252 and stores a literal "?" for anything
  outside it: "ЛЕБЕДКА" became "???????" and "Māori" became "M?ori", while the XMP half - UTF-8 by
  definition - held both correctly. IIM carries no charset unless told, so a reader is guessing
  either way and UTF8 is the only declaration that is true. `-charset iptc=UTF8` is not a substitute
  and changes nothing, on argv or in the argfile.
  **The hazard is pre-existing data, not new writes.** Changing the declared charset makes exiftool
  re-encode IIM fields the write never touches: a City already reading "Zürich" went from c3bc to
  fc under a block now claiming UTF8, which is mojibake. Whether that matters is a property of the
  library, so it was measured rather than assumed - across all 58,568 photographs queued for the
  photo index's write-back, exactly two carry any other IIM text field (`By-line`,
  `CopyrightNotice`) and both are pure ASCII, which re-encodes to itself; one file already declares
  UTF8. A file arriving later with a non-ASCII `City`, `By-line` or `Headline` is the case to
  re-measure before trusting this.
- Every write also sets `-IPTCDigest=new`, because it always changes the legacy IIM block and
  Photoshop stores that block's checksum so Adobe apps can tell whether a non-XMP-aware tool edited
  IIM behind XMP's back. Left stale, Bridge and Photoshop offer a metadata-conflict prompt on a file
  nobody edited — a nuisance rather than a real disagreement, since both halves get identical text.
  **TIFF needs a second, digest-only invocation.** On exiftool 13.55 a single call that both changes
  IIM and sets the digest gets it right on JPEG and PSD and wrong on TIFF, storing a value matching
  neither the block before the write nor the block after it. Not our argv: plain exiftool does the
  same in either argument order, with or without clearing the old digest in the same call, and on a
  TIFF carrying no digest as well as one that does. So `reconcileTIFFDigests` runs a second pass over
  any TIFF target, best-effort — the caption is already written by then, and a digest failure must
  not unwind a good write. It costs a second full rewrite: 85 files and 21.7 GB of the photo index's
  58,196-file write-back set, roughly 38 minutes of Wi-Fi.
- Field → tag mapping (dual-write EXIF/IPTC/XMP so both older and newer metadata consumers see it):
  - Title → `IPTC:ObjectName`, `XMP-dc:Title`
  - Description → `IPTC:Caption-Abstract`, `XMP-dc:Description`,
    `XMP-iptcCore:AltTextAccessibility` (the IPTC 2021.1 accessibility field — same text, since the
    description already *is* a description of the image; Lightroom Classic 12.3+ surfaces it, and
    WordPress plugins read it to fill the alt attribute. `ExtDescrAccessibility` is deliberately not
    written: it's for a longer description of a complex image and there's no separate source for it)
  - Keywords → `IPTC:Keywords`, `XMP-dc:Subject`
  - GPS → `GPSLatitude`/`GPSLatitudeRef`, `GPSLongitude`/`GPSLongitudeRef`, optional
    `GPSAltitude`/`GPSAltitudeRef` — Ref tags derived from the value's sign so southern/western
    coordinates read back with the correct hemisphere.
  - Focus distance → `EXIF:SubjectDistance` (metres) + `XMP-exif:SubjectDistance`. The app reads
    focus distance for display from the Olympus `FocusDistance` MakerNote, which other apps
    (Lightroom, Photo Mechanic, DxO) don't surface; copying it into the standard SubjectDistance tag
    on write makes it visible downstream. Per-file-unique like Title, so it rides the single-file
    write path only (never the batched overload), and is written only when the MakerNote yields a
    usable finite positive distance — a blank field, an "inf" reading, or `0` writes nothing.
  - Shot identity → `XMP-xmpMM:DocumentID` (this file's frame), `XMP-xmpMM:OriginalDocumentID`
    (the RAW it came from) and `XMP-photoshop:TransmissionReference` (the capture set). Each is
    `serial-frame`, e.g. `BJSA13381-1085082`: the camera writes no identifier of its own, and a
    content hash stops matching once a RAW is developed. Derived rather than random so the Mac, the
    iPad and a backfill agree; see `ShotIdentity` for the parent rule. Proven 2026-10-04 to survive
    DxO PhotoLab and Silver Efex into TIFF and JPEG exports, where the JPEG loses the maker note
    and so the serial. Written on process/move only. The iPad cannot read the serial (a maker-note
    field ImageIO does not expose), so it takes it from a Settings table of camera model to
    serial, writes the ids into the XMP sidecar, and the Mac's import carries them into the
    library copy and any JPEG it develops. A model with no entry gets no ids.
  - Camera look → `IPTC:SpecialInstructions` + `XMP-photoshop:Instructions`. The in-camera
    creative-dial settings (profile hue sliders, Colour Creator colour/strength, mono filter, grain,
    shading, tone curve, the profile's own contrast/sharpness/saturation, the art filter with its
    effect/partial-colour/B&W-filter/tint options, and the plain picture modes with their sliders,
    `PictureModeEffect` and `Gradation`) as one readable string
    built by `CameraLookParsing`, with every value left
    at its default suppressed so ordinary frames get no write at all. Only Natural with nothing
    dialled is silent — Muted, Monotone, Underwater and i-Enhance are distinct renderings and are
    recorded even when untouched. B&W filter and tint can arrive by three mutually exclusive routes
    (monochrome profile, Monotone picture mode, art filter), each with its own tag and its own value
    numbering, so they are never read through a shared table. The same firmware leaks a Monochrome
    Profile's filter and grain onto every Colour Profile frame after it in an Art Bracket, so the
    monochrome filter and tint are read only on Monochrome Profile frames, and grain is dropped on
    Colour Profile frames, which cannot set it. The Partial Color filter's ring
    position is reported as a colour name rather than the bare index exiftool gives, from a table
    measured by shooting a hue wheel at all eighteen stops: stop 0 is yellow and each stop steps
    20 degrees down in hue. Instructions is the
    destination because a probe of six candidate fields found it one of only four DxO PhotoLab
    surfaces, and the only one of those not already used. Legacy IPTC IIM caps SpecialInstructions
    at 256 characters where XMP has none, so the IIM half is truncated and the XMP half always
    carries the full string. Per-file-unique like Title, so single-file write path only.
    Read from the JPEG, which is where the applied look lives — the ORF deliberately stays at the
    neutral mode-dial value so a later RAW edit isn't pre-committed to the in-camera rendering.
    The camera's `*` "profile has been edited" indicator is not recoverable: it compares against the
    slot's saved baseline, and the file only carries current values. The values make it redundant.
  - The same string also carries the two **white balance** menu settings, which are not creative-dial
    settings but belong here for the same reason — no standard EXIF tag holds either. The
    compensation is `Olympus:WhiteBalanceBracket` (0x0502), two signed values that exiftool declares
    as one and misnames (it is compensation, not bracketing; reported upstream as exiftool issue
    462), rendered in the camera's own letters as `wb A+4 G+2` so the string carries no sign
    convention to misread. Keep Warm Color is `Olympus:WhiteBalance2` (0x0500) and renders as
    `wb warm off`; it is legible only under Auto WB, because on a preset or Custom WB frame that tag
    carries the WB mode instead, so anything else is reported as nothing rather than as a default.
    A Custom WB frame also carries its dialled Kelvin (`Olympus:WhiteBalanceTemperature`), rendered
    ahead of the shift as `wb 5800K A+3 G+3`. Auto records no Kelvin and a preset's is its own
    fixed value, so neither is reported. The look strip shows the same three settings in its own
    White Balance group.
    Unlike the look settings this is recorded for documentation, not recovery: the shift survives
    into the raw as-shot neutral and a RAW processor already applies it (measured through
    `CIRAWFilter` — blue-amber moves `neutralTemperature`, magenta-green moves `neutralTint`, both
    monotonic across ±4, and it survives the DNG detour in `AsShotNeutral`). What no processor shows
    is the setting in the camera's own units, which is what this records. The raw therefore needs no
    write and does not get one; the JPEG, where the shift is baked into pixels and the numbers are
    gone, is where the record earns its place.
- **iPad divergence:** no `exiftool`, so there's no in-place write at all — `NativeMetadataWriter`
  always writes a `.xmp` sidecar instead (see its doc comment), and on iPad that sidecar is staged in
  local app storage, never on the camera/card itself, keyed by original filename + size rather than
  path. The sidecar only reaches the original file's actual tags later, via
  `ExifToolClient.foldInSidecarIfPresent(for:)` once the file (copied at Process & Move, below) is on
  a Mac. See docs/ARCHITECTURE.md "iPad file access & sidecar staging" for the reasoning.
  Focus distance is a further casualty of the same gap: `OlympusMakerNoteReader` deliberately reads
  only the five grouping tags, so nothing lands in `SubjectDistance` on iPad — it's recovered and
  written during the Mac-side import (`IPadImportService`), which reads the Olympus MakerNote via
  exiftool. The camera look is a casualty of the same gap and is recovered the same way.

### Headless write-back (`SwiftSelect writeback`)

The same write, driven from a file instead of the UI, for a job too large to
click through: SwiftPhotoLog's index holds 57,071 model-written captions that
exist nowhere but the index, and the photographs they describe are on the NAS.

    SwiftSelect writeback --manifest FILE --log DIR [--quiet SPEC] [--limit N]
                          [--workers N] [--keep-local] [--dry-run]
    SwiftSelect evict --manifest FILE [--dry-run]

- **The manifest is JSONL**, one photograph a line — path, hash, bytes,
  description, keywords — emitted by `swiftphotolog writeback`. The backend
  chooses the work and the order; this writes what it is given and decides
  nothing.
- **Description and keywords only.** No title, no GPS: the fields go through the
  same `ExifToolClient` write as the UI, so the tag mapping above is the tag
  mapping here, and there is no second copy of it to drift.
- **Two logs, append-only.** `writeback-done.jsonl` records path, pre-write hash
  and time, and is written only on success, so a re-run skips what landed and
  retries what failed. `writeback-failed.jsonl` records the reason.
  The done log is also what the backend's `rekey` reads: the write changes the
  file's hash, and the log is the only record tying the new file to the row that
  described it.
- **Quiet hours** (`--quiet "17:00-21:30,..."`) pause the run between files
  rather than mid-write, because the NAS is shared with the people living around
  it. A window that wraps midnight is understood.
- **The timeout scales with the file.** exiftool rewrites the whole file — copy,
  then rename — so a write costs read plus write, twice the bytes across the
  link, and a fixed timeout tuned on local files gives up on a 117 MB DNG over
  Wi-Fi. `WriteBackPlan.timeoutSeconds` sizes it from the measured 19 MB/s with
  a 3x margin and a 12 s floor.
- **exiftool's backup is kept until the picture is proven unchanged.** Each write
  compares the image-data hash before and after, and only then deletes the
  `_original`; a write killed on timeout removes the temp file it left behind.
- **`--workers` lanes** overlap the fixed per-file cost on a wired link; on Wi-Fi
  the link is the wall and lanes buy about 13%.
- **iCloud placeholders are fetched before exiftool starts.** The allowance is
  sized on every byte the lanes are fetching at once, at 8 MB/s with a 90 s
  floor, because the provider shares one download between them: about 10-11
  MB/s in all during a run, so eight 280 MB DNGs take around 200 s and a small
  JPG queued behind them waits as long. A timed-out fetch is never cancelled -
  the provider goes on downloading it - so its bytes keep counting against later
  fetches until it lands. Forgetting them turned one slow file into ten failures
  in a row (2026-09-26).
- **`--keep-local` and `evict`.** The batched iCloud run keeps woken bytes so the
  index can hash the rewritten files, then `evict` hands the batch back, eight at
  once: each call is a ~0.55 s round trip to the provider whatever the size, and
  a real 4,993-file batch took 10 minutes against 1 h 55 m one at a time. It
  gives back only what the provider says it holds, and never touches a file
  outside a provider - on the NAS that would be a delete.
- **It stops on ten consecutive failures.** One unreadable file must not end a
  run; a dead mount must not spend a night logging 50,000 of them.
- `--dry-run` reports what it would write and touches nothing; `--limit` caps a
  first cautious pass.

## 4. Rename

- Deterministic pattern: `sequence_batch_YYYYMMDD_HHMM_[artfilter]_camera_lens.ext`.
- The `[artfilter]` segment covers every deliberately-chosen look, not just Art Filters: an active
  Art Filter effect wins, else a creative-dial `PictureMode` (`Color Profile 1-4`, `Monochrome
  Profile 1-4`, `Color Creator`), else a stacked-image state, else multiple exposure. Plain
  mode-dial looks (Natural, Vivid, Portrait...) get no segment — they aren't a chosen look.
  Note `PictureMode` 17 prints as "Art Mode" but is Colour Profile 4 on the OM-3, and is remapped.
- Sanitize for filesystem-safe characters; resolve collisions deterministically (never silently
  overwrite).
- `Batch` is a manual per-session label, not GPS-derived — GPS enrichment and renaming are
  deliberately decoupled.
- Title auto-populates from the filename stem as a starting point (still user-editable).

## 5. Process & move

- Scopes: single image, capture set, current (manual) selection, or the whole session. On the iPad
  the session scope leaves out files already processed; the other three always reprocess.
  - "Current (manual) selection" prefers the preview filmstrip's ring-selection (§1) when the user
    has narrowed it to a proper subset; otherwise it falls back to the grid's multi-select, expanded
    to full capture-group membership. This lets the filmstrip's narrowing double as a process/move
    scope, not just a preview-picker.
- Copy-first — never deletes from the source (SD card).
- Destination routing by file type (example from the reference app; adapt paths to taste):
  - RAW → `<library>/<Month>/<DD>/`
  - JPEG → `<library>/<Month>/<DD>/jpg/`
- Verify copy (size + SHA-256) before marking source-safe.
- The copy lands under a hidden staging name and is renamed to its real name only after the metadata
  write succeeds, so the file never exists at its final name in a half-annotated state. Without this,
  anything watching the library folder can index it in the gap and cache it: DxO PhotoLab was
  observed doing so and then showing empty Title and Instructions (the only two fields not already
  present on the source) long after the correct values were on disk. Any XMP sidecar produced by the
  write is renamed alongside it, since `foldInSidecarIfPresent` matches on basename.
- Successfully processed files auto-skip from the current session view.
- Videos take a different destination and none of the metadata work — see §9.
- **iPad divergence:** the destination library is a fixed local folder inside the app's own sandbox
  (`Documents/ProcessedLibrary`), not user-picked — a Google-Drive-mounted destination was considered
  and ruled out (Drive's background sync could race with the copy+SHA-256 verify above). See
  docs/ARCHITECTURE.md "iPad file access & sidecar staging".
- **Open in myGreycard (iPad, RAWs only).** One frame can be edited in myGreycard (greycard-ipad)
  before its set is processed. The button copies the RAW, verified, under the name Process & Move
  would give it, and writes the same `.xmp` sidecar, into `Handoff/` in the App Group
  `group.photos.briansmith.handoff`, then opens `mygreycard://open?file=NAME`. myGreycard writes
  the sidecar's title, caption, keywords, GPS and shot ids into its JPEG export and empties the
  folder once the RAW is open. Nothing is marked processed and `ProcessedLibrary` is untouched, so
  a later Process & Move runs as usual. The art-filter note, camera look and focus distance are
  left out: the export is myGreycard's rendering, not the camera's. (`HandoffService`)
- **Finishing iPad-processed files on the Mac.** An iPad-processed file is only half done: with no
  `exiftool` there, the in-camera art filter reaches neither the filename nor the keywords, and
  description/keywords/GPS live only in the `.xmp` sidecar beside each image. The Mac app's "Import
  from iPad" sheet completes them, as a batch with no review step (reviewing already happened on the
  iPad).
  - **Transport is manual and out of scope.** The import takes any local folder; how the bytes got
    there is not the app's concern. Two routes work: dragging `ProcessedLibrary` out of Finder's
    Files tab over USB, or sending it from the iPad's Files app to an SMB share hosted on the Mac.
    Neither clears the iPad copy — Files downgrades a cross-provider transfer to a copy even when
    Move is chosen — so deleting the source on the iPad is always a separate manual step. Prefer a
    Mac-hosted share over a NAS: the files then land on local disk, where the import's `trashItem`
    cleanup works (it routinely fails on network volumes, which have no `.Trashes`) and the SHA-256
    verify isn't reading every RAW back over the network. iCloud is ruled out for the same reason as
    Google Drive above: lazily materialized placeholders race with the SHA-256 verify.
  - Per file: read the maker notes with `exiftool` for the art-filter token, read the sidecar back,
    rebuild the filename (identical to the iPad's, plus the Olympus art-filter segment the iPad cannot read; a Lumix look is already in it — both apps derive
    camera/lens/capturedAt from the same reader, so there's no naming drift), and re-run the ordinary
    Process & Move above with the exiftool writer. That write of title/description/keywords/GPS into
    the destination copy *is* the sidecar being folded into the image, and the standard auto-metadata
    rules (§6) are what put the art filter into the keywords and the "In camera effect" note into the
    description.
  - Source image and sidecar are trashed only after the destination copy verifies, then emptied
    directories are pruned up to (never including) the picked folder. A partially failed run is
    therefore safe to re-run over the same folder — it only sees what was left behind.
  - A file whose sidecar is missing or unreadable, or whose name this app didn't generate, is
    **skipped and named in the failure list**, left untouched. Importing it bare would silently
    discard the iPad session's descriptions, keywords and GPS.

### RAW develop

Right-click a capture set (or a RAW in the preview filmstrip) → **Develop RAW** renders that RAW to a
JPEG variant with Apple's RAW engine and joins it to the capture set as an ordinary member, editable,
saveable and processable like any other file. It is not a develop UI: the render is at the filter's
default settings, the point being Apple's engine applied to the file as the camera recorded it.

- **Decoder routing**, checked per file, because decoder support is per *camera model*, not per
  format:
  1. the file's own `supportedDecoderVersions` contains `9` → decode direct at v9;
  2. else, if Adobe DNG Converter is installed → convert to DNG in a temp directory and decode that
     at `9.dng` (the DNG pipeline is model-agnostic, which makes this the general answer for an
     unsupported body);
  3. else → decode at the newest version the file itself offers.
  No maintenance is needed when a body joins the decoder-9 list — it simply starts taking branch 1.
- **Naming**: the decoder that actually ran goes in the filename's art-filter slot and the keywords
  as `RAW9`/`RAW8` (§4). It is decoder-honest, not aspirational: a file that had to fall back reads
  `RAW8`. A developed file never gets the `sooc` keyword, and never gets the "In camera effect"
  description note — a RAW carries no in-camera effect. An iPad-developed JPEG reaches the Mac's
  import as a plain `.jpg`, so there the `RAW9`/`RAW8` keyword alone marks it as developed. The
  app's own keywords (decoder, camera, lens, art filter, `sooc`) always keep the app's spelling:
  AI providers are asked for lowercase keywords and echo `RAW9` back as `raw9`, so a case variant
  is respelled in place rather than kept.
- **Storage**: the derivative is staged in Application Support, never written to the SD card (which
  may be full, and stays in use across a multi-day trip — the same reasoning as the iPad's sidecar
  staging). It is trashed once Process & Move has verified it into the library — but **not until the
  folder is left**. Trashing it at process time would take its tile out of the grid and filmstrip on
  the reload that follows, so the frame just processed would disappear instead of showing its
  processed check mark. Holding it means the derivative behaves like every other file for the rest of
  the review pass, and re-developing after the sweep is a couple of seconds from the RAW that is
  still there.
- **iPad divergence**: iPadOS cannot write a DNG (ImageIO lists no DNG output type), so the iPad
  develops only the bodies its OS lists decoder 9 for (the OM-3 since iPadOS 27.3), probing one
  file per camera at folder load. For those it offers **Develop RAW**, which renders into the same
  app-storage staging as the Mac, splices the JPEG into the capture set and stages `RAW9` plus the
  RAW's own description, keywords and GPS in the derivative's sidecar draft. Process & Move then
  names and copies it like any other file. A processed derivative is removed on the next load of
  its folder — deleted outright, since the iPad app container has no Trash — matched by filename,
  because the recorded path embeds a container ID that changes on reinstall. Settings > Staged
  Edits > **Clear Developed RAW JPEGs** sweeps the store by hand, for leftovers whose card has
  since been reformatted.
- For any other RAW (the S9 `.RW2` on 27.3) the iPad instead offers **Mark for RAW develop**, which
  stages a marker keyword in the sidecar and badges the tile; the marker rides Process & Move into
  the destination `.xmp`, and the Mac's "Import from iPad" develops the file via DNG and strips the
  marker. The marker is never shown in the keyword field and never reaches the library copy's
  keywords.
  - A develop failure at import time is reported but does not fail the import: the RAW itself is
    already verified into the library by then.

## 6. AI-assisted suggestions

- Backend-agnostic: a small provider interface (think: local Ollama server vs. a cloud API like
  OpenRouter) behind one prompting/parsing layer. Adding a backend should mean writing one new
  provider, not touching prompt/parsing logic.
- Group-aware: one AI pass runs on the capture-set representative image; the user applies the
  resulting draft description/keywords to all group members at once.
- **Batch suggestions:** one AI pass per capture set, across many sets, run
  unattended. Scope is the grid's multi-selection when two or more sets are selected (one selected
  tile is the cursor, not a selection) and otherwise every set in the folder; sets that already carry
  a description are left alone unless the user asks for those to be re-described too. Each set gets
  its own image, its own prompt and its own answer, and is saved as soon as it comes back — so
  cancelling keeps everything already written, and a failure on one set costs only that set. Sets are
  processed one at a time, since every provider is a single model answering one request at a time.
  This is deliberately *not* the existing Suggest button's multi-selection behaviour, which sends one
  image and applies that single answer to every selected set — right for a burst of one subject,
  wrong for a whole card. Location context and the eBird candidate list are looked up per set from
  the representative's own embedded GPS, falling back to the Timeline point for its capture time, and
  that location is treated exactly as it is on a photo the user opens: it feeds the prompt and the
  eBird region, its city/county/state keywords are folded into what gets written, and the coordinate
  itself is written (with a looked-up altitude). A batch and a manual Suggest-then-save therefore
  leave a photo in the same state, rather than a shoot ending up located only where the user happened
  to look. Built on the Mac first and then ported to iPad, where the
  writes are staged sidecars like every other iPad save, and the scope is what the Active/Skipped
  picker is currently showing.
- Prefer sending a RAW/unfiltered image to the AI over a heavily in-camera-filtered JPEG
  representative when both exist in a set — an Art-Filter-Bracket JPEG (monochrome, grainy, etc.)
  skews AI description/keyword output toward the filter effect rather than the actual scene.
- Vision-capability pre-check before sending an image request (don't send a vision request to a
  text-only model).
- **A hand-typed keyword hint survives the suggestion.** Keywords the user adds to the field before
  pressing Suggest (typically to steer a species ID) are sent to the model as trusted context *and*
  re-attached to the front of its result afterwards, deterministically — the prompt asks the model to
  keep them, but only capable models comply, and a small on-device one dropping the hint is what the
  user actually sees. Keywords loaded from the file are not force-preserved, so a re-suggest can still
  drop a stale one. Baseline is what was loaded when the photo was selected, so the hint keeps
  steering repeat Suggest runs until the selection moves
  (`MetadataEditParsing.userAddedKeywords`/`merging`). The prompt additionally asks the model to
  mention a hinted keyword **in the description** when it can see the thing named — a hint is often the
  user pointing at a subject they want written up (a sculpture, a landmark), not just a keyword to
  carry. That half is model compliance, not a guarantee: nothing can force prose about the hint.
- Fallback chain for timeouts/empty responses: retry once with a cropped, lower-effort request
  before surfacing a failure to the user. Log request timing/payload size for diagnostics.
- Auto-applied metadata rules at save/process time (not shown live in the editable fields):
  e.g. a "straight out of camera" keyword on unedited JPEGs, and an appended note when an in-camera
  filter/effect was active.
- Location context: once a capture set has GPS (embedded or Timeline-suggested), reverse-geocode it
  to city/county/state, add those as keywords, and pass them to the AI prompt as scene context (helps
  with plausible local wildlife/plant identification) — see §7.
- Beyond the reference app: an eBird region-species candidate list (verified actually recorded near
  the photo's GPS fix) is added to the prompt for bird identification, and an optional, user-toggled
  "Crop to Subject" crop is sent instead of the full frame when a subject is detected — both added to
  reduce species-ID fabrication on small/distant subjects. The crop toggle defaults off and is a
  deliberate per-session choice (Toggle next to the AI model picker in the Metadata panel), not
  automatic: on a general scene (e.g. a street shot) it can isolate an incidental foreground object —
  a parked car, a lamp-post — instead of the scene the user meant to describe, so it's meant to be
  switched on only for close, small/distant subjects (birds, flowers, or otherwise). Turning the
  toggle on (or switching photos while it's already on) immediately computes and shows the crop —
  it no longer waits for a Suggest click. The crop itself is `SubjectIsolationService`'s AI pick by
  default, but the user can override it on the big preview (`PreviewPanelView`): on the Mac by
  click-dragging a rectangle (a plain click, or the "Reset to AI Crop" button, reverts to the AI
  pick); on iPad the same drag-to-box works and a **tap** additionally picks whichever detected
  subject is under the finger (`SubjectIsolationService.subjectInstanceRect`), so a touch can choose
  between several subjects — the "Reset to Auto Crop" button reverts. See `docs/ARCHITECTURE.md`
  "eBird species-list cache".
- **iPad divergence:** every provider except Ollama, whose daemon can't run on iPad: on-device MLX
  (`mlx:`) and Foundation Models (`foundation:`), plus cloud OpenRouter (`openrouter:`) and Google
  (`google:`). Subject isolation ("Crop to Subject") now
  works on iPad too — the toggle lives in the metadata sheet, and the big preview swaps its zoomable
  scroll view for a static Fit canvas whose overlay takes a drag-to-box crop or a tap-to-pick subject
  (see the "Crop to Subject" bullet above); off, the AI image is sent full-frame. On-device MLX needs
  the Metal/memory setup in
  `docs/MLX_PROVIDER.md` ("On-device (iPad)"); the recommended/default on-device model is
  **gemma-3-4b** (good keywords + descriptions in seconds). Small models (FastVLM-0.5B) use a
  `.compact` prompt profile — no copyable JSON keyword example, and species-ID instructions gated on
  the on-device scene-triage category — selected per-model (`PhotoBrowserViewModel.compactPromptModels`,
  toggled in Settings); larger models keep the full prompt. OpenRouter, Gemini and eBird API keys live in
  iCloud Keychain via `APIKeyStore`, so keys entered on the Mac appear in the iPad Settings sheet too;
  shell env vars don't reach an installed app.
- **iPad eBird divergence (binomial via local lookup):** the eBird candidate list is wired in, but the
  iPad sends **common names only** (halves the prompt for the small model) and, since small models don't
  reliably reproduce a Latin binomial (they omitted it, or on a stuck ID grabbed the alphabetically-first
  candidate), attaches the scientific name itself via a deterministic lookup after the response
  (`EBirdCandidateFormatting.attachScientificNames`). That lookup is deliberately conservative: whole-word
  matching (a wrong-binomial guard — substring matching once turned an egret into *Branta bernicla*),
  matches only the description + the user's own trusted keywords (never the model's fresh keywords, which
  can contain a hallucinated candidate), and only for an exact common name (a hedged "possibly a screech
  owl" gets no binomial — a safe miss). The prompt also tells small models to describe a bird generally
  rather than force a species when unsure.

## 7. GPS enrichment from Timeline export

- Source: a Google Timeline JSON export, synced down from Google Drive and imported idempotently
  into a local SQLite cache (via GRDB.swift — see `TimelineLocationCache`) keyed by a normalized
  record identity, so re-imports don't duplicate rows. The sync/import check runs on app launch,
  on every folder open/navigate, and on demand via the "Refresh Timeline" button, so a
  `Timeline.json` replaced mid-session is picked up without relaunching.
- **iPad divergence:** Google Drive Desktop's mounted filesystem path isn't available on iOS, so
  there's no automatic glob/copy-down (`TimelineDriveSync` is macOS-only). Instead the user locates
  `Timeline.json` once through the Files document picker (Drive registers as a Files provider) and
  the app persists a security-scoped bookmark, re-importing from it on launch/folder-load exactly
  like the Mac's sync check. GPS suggestions are also applied read-only (no editable lat/long
  fields), straight onto the asset, since the iPad metadata panel has no GPS text fields.
- Matching: nearest-timestamp lookup, but **only within a bounded window** (30 minutes in the
  reference app — tune based on real coverage density). No match within the window → leave GPS
  blank; never guess.
- Never overwrite GPS or altitude that already exists in a file's own EXIF — camera-recorded data
  always wins over inferred data.
- **Altitude is not trusted from phone-based Timeline data.** Phone GPS chips have poor vertical
  accuracy and WIFI/cell-based positioning has none; timeline `altitude` fields are frequently
  implausible (large fractions negative/underground in the reference app's data). Always leave
  altitude blank from timeline matching and separately look it up from a ground-elevation service
  (USGS EPQS inside the US, Open-Meteo elsewhere) keyed by the applied lat/lon. Cache elevation lookups by rounded coordinate to
  avoid redundant network calls for capture sets shot at the same spot.
- Reverse geocoding: once GPS is set (embedded or Timeline-suggested), look up place/city/county/state
  (via OpenStreetMap Nominatim at zoom 14, so a rural photo gets its hamlet, not just its county) once per capture set per session, merge the non-blank fields into the
  keyword edit buffer, and keep the result available as AI prompt context (§6).

## 8. Privacy / repo hygiene

- Any Timeline export JSON and any local location-cache database must be gitignored — never commit
  real location history.
- No API keys or secrets committed; read from process environment.

## 9. Videos

Cards come back with clips on them as well as stills, and they have to be dealt with in the same
pass — not left behind for a separate trip through Finder.

- Videos (`.MOV`, `.MP4`) appear in the source grid alongside the photos, in capture-time order.
  `AVFoundation` supplies the two things the grid needs: the clip's creation date and its duration
  (there is no `CGImageSource` for a movie, so the still reader cannot see one at all). A clip with
  no readable creation date falls back to the file's modification date.
- The tile is a poster frame with a video badge (a camcorder, not a play triangle — nothing in the
  grid plays, so a triangle would offer a control that isn't there) and the running time on it.
- Each clip is its own capture set, always. None of the six grouping checks (§1) can speak for a
  video — no shot counter, no interval index, no render signature — and the one-second gap is
  meaningless against a still shot while the camera was rolling.
- The preview pane plays the clip, with the app's own transport: play/pause, a scrub slider, and a
  strip of ten stills from across the clip that jump the playhead when clicked. Deciding whether a
  clip is worth keeping mostly means finding whether any of it is usable, which the strip answers at
  a glance and the slider answers by dragging — without sitting through the whole clip. The slider
  seeks live as it moves rather than on release. Nothing autoplays: stepping through a card with the
  arrow keys would otherwise start audio on every clip it passed.
- Playing and scrubbing run straight off the card, with no copy to local disk first. Measured on the
  reference card: 64 MB/s sustained read against a 4K clip's own 9.5 MB/s, and 0.386s to build the
  ten-frame strip for a 91-second clip.
- Skip works exactly as it does for a photo: same per-folder store, same Active/Skipped filter.
- No metadata. The metadata panel shows filename, duration and recorded time, and says where Process
  will put the clip. There is nothing to edit, nothing to save, and no sidecar is ever written
  beside a video.
- Videos are never sent to an AI provider, and a set holding nothing but video is not a batch-run
  target — so the button's count matches what a run will actually do.
- **Process & Move** copies a clip to `~/videotmp/<batch>/`, keeping the camera's own filename
  (`H1076833.MOV` stays `H1076833.MOV`) — the batch folder is what carries the session label. With
  no batch label set, clips land loose in `~/videotmp/` itself, where a forgotten label is obvious
  rather than hidden under an invented name. A name that is already taken gets `_1`, `_2` and so on:
  the camera restarts its numbering, so two cards can carry the same filename into one batch.
- The copy is verified the same way a photo's is — size plus SHA-256, into a hidden staging name,
  renamed into place only once verified — and the source on the card is never touched. An 866 MB
  clip off a card reader takes long enough that a watcher could otherwise read a partial file.
- `~/videotmp` is a holding area for whatever editing tool takes the clips next, not a library:
  there is no date routing, no rename and no metadata write, which is why videos are grouped by
  batch rather than by capture date.

### On the iPad

The iPad cannot reach `~/videotmp` — it cannot reach anything outside its own sandbox — so Process
stages a clip inside the same package the user already moves off the device, and the Mac's import
finishes the move:

    Documents/ProcessedLibrary/Videos/Skomer/H1076833.MOV    batch "Skomer"
    Documents/ProcessedLibrary/Videos/H1076833.MOV           no batch set that session

The batch label rides in the directory because the filename is reserved for the camera's own name.
Staging uses the same copy-verify-rename as the final move; only the destination root differs.

On the Mac side, "Import from iPad" recognises a clip by its type and routes it to
`~/videotmp/<batch>/`, reading the batch back out of the folder it was staged under, and skipping
everything the still path does to a file: no sidecar to fold in (there is none), no app-generated
filename to parse, no maker notes, no RAW develop. It works whether the user copied the whole
package across or just the one batch folder out of it. The staged copy is trashed once the move is
verified, and the emptied folders are pruned with the rest.

## Ideas, not started

In priority order — the rest of the visualiser first.

- **Camera-look visualiser, group 6.** Groups 1 and 2 shipped 2026-08-10 and groups 3 to 5 on
  2026-08-11 (§1), so what remains is **provenance** alone: which of the three B&W routes supplied
  filter and tint, and the ORF/JPEG divergence. It is diagnostic rather than photographic — the one
  group whose audience is someone debugging the parser rather than someone reading their own
  photograph — which is why it is last and why it is meant to be collapsed by default.

  The history below is kept because it is the record of what was measured and what was decided, and
  those decisions are load-bearing in code that is now shipped.

  Unlike group 2 this needed
  design decisions before code: whether `ToneLevel`'s highlight/mid/shadow are one spline or three
  independent pivots, and where each pivot sits on the curve and how far along it each one reaches.
  Expect that to need measuring off real frames the way the three rings were, rather than being
  readable off the maker-note alone.

  How `Gradation` composes with them is **not** among those questions, as of 2026-08-10: it cannot,
  because the two never coexist. Gradation belongs to the standard picture modes and the
  highlight/mid/shadow curve to the Color and Monochrome Profile modes, so no frame carries both,
  while contrast sits on top of either. The composite is therefore always one tonal control composed
  with contrast — a much smaller thing to draw than a gradation preset stacked on three tone axes.

  **Corrected 2026-08-11 by group D** (`scripts/README.md` "Groups D and E measured"). "Contrast
  sits on top of either" is wrong, and measurably so: when `Gradation` is anything but Normal the
  camera **ignores** `PictureModeContrast` completely. High Key contrast 0 against High Key contrast
  +2 is the identity curve to 1.2 levels, while the same dial change under Normal moves 20.2. The
  maker note still records the ignored value, so **the view must suppress contrast whenever
  `Gradation != Normal`** rather than trusting the field — drawing it would show a 20-level bend the
  photograph never received. This makes the graphic simpler, not harder: with a gradation preset set,
  the composite *is* the gradation curve. Confirmed on all three presets, not generalised from one:
  High Key +1.2, Low Key +1.0 and Auto -0.6 are all the identity curve, against a Normal control of
  +20.2. **Corroborated outside this app, 2026-08-16**: OM Workspace ignores its own Contrast slider
  under a gradation preset too — so this is the rendering model, not a quirk of in-camera JPEGs.
  Workspace leaves the slider enabled while it does nothing, and so does the camera menu (checked on
  the body 2026-08-16) — which is the presentation this app deliberately does not copy; "unused"
  says the same thing without inviting the user to dial a number that will not land.

  **The composite is one grey curve, not three.** `ToneLevel`'s controls were suspected of curving
  the channels apart, because the per-channel spread ran near a third of each deviation — but that
  was the measuring rig's own colour cast, not the camera. Reshot under a neutral white balance the
  spread collapses (Highlight +7: 9.4-10.1 down to 3.04), and what is left is at most a tenth of the
  deviation and inseparable from the residual cast. Nothing a 220pt strip could render.

  **Also answered 2026-08-11 by group E: the tone curve and contrast are mode-independent, so the
  app stores one table, not one per picture mode.** Monochrome Profile and Color Profile render
  Midtone +7 within 0.1 of a level of each other and Shadow -7 within 0.0; Natural and Color Profile
  render Contrast +2 within 0.2. All are far inside the rig's ~2-level cross-run repeatability.

  **Decided 2026-08-10, before shooting.** Draw **one composite result curve**, not the camera's and
  OM Workspace's two (Highlight-and-Shadow on one, Midtone on a second). That split is a grouping
  artefact of their editing UI: it shows what was dialled in rather than what came out, which is the
  opposite of what this overlay is for. Workspace is also not a reference for the shape — it offers
  a -10 Shadow the camera's own ±7 range cannot express, so what it draws is its own developer's
  rendering, not the camera's. **Contrast folds into that curve too** and therefore moves from group
  4 to group 3, leaving sharpness and saturation as the sliders. **High Key and Low Key are drawn as
  measured curves in their own right** — not folded in with the tone sliders, since they never
  appear alongside them. **Auto cannot be drawn at all**: it is a scene-adaptive local operator with
  no single curve to find, so it stays the flag the parser already makes it (`gradationIsAuto`) and
  the view names it rather than drawing it.

  **The curve is the result; the values are what you dial.** Those are two different questions and
  the graphic should answer both. Reading an existing image, what matters is the tone response the
  frame actually got — so the curve is the composite, with the individual settings not separately
  visible in it. But wanting that look *again* means needing the numbers to set on the camera, which
  the composite by construction cannot show. So the drawn curve carries its originating values
  alongside it, revealed on hover rather than shown permanently: the settings are the secondary
  question, and printing five numbers over a 220pt strip would crowd out the shape. Same argument as
  the disc in §1 — draw the result, keep the reading available.

  Measurement tooling and the ~41-frame shot list are written — see
  `scripts/README.md` "make-tone-ramp.py and measure-tone-curve.py". The decisive experiment is
  first in that list: whether the pivots compose independently, which decides whether this is three
  measured basis curves or a grid. Because each tonal control lives in its own picture mode, the
  shot list carries a separate reference frame per mode, and it also asks whether contrast and the
  tone curve mean the same thing across modes — which decides whether the app stores one table or
  several.

  **Answered 2026-08-11 by group A** (`scripts/README.md` "Group A measured"). Contrast composes
  with Highlight serially and independently — 0.46 rms against a 3-level threshold — so Picture Mode
  contrast is a **separate stage** applied over the tone-level curve, not part of the same basis.
  The three tone levels do **not** compose independently: additive offset is the best of the three
  models tested but is wrong by up to about 8 levels in the upper midtones.

  **Decided: compose the tone levels additively and accept that error.** Eight levels is about 3
  percent of the range on a 220pt strip whose job is to show the shape of what the camera did — it
  does not change which way the curve bends or where it pivots, which is the whole content of the
  graphic. So this stays three measured basis curves plus a contrast stage; it does not become a
  grid. The alternative was ~30 more frames to tabulate combinations the viewer cannot see.

  That is a decision about *this* use case, not a claim that the interaction is uninteresting. If
  the composition itself is ever worth studying — how a camera's tone controls really combine is a
  fair question in its own right — the cheapest next probe is the same pairs at intermediate
  strengths (H+4 & S−4 against H+7 & S−7) to see whether the residual scales with the applied
  displacement. That separates a modellable effect from one that would have to be tabulated, for
  four frames. Group A's residuals are suggestive but three points cannot fit anything: at input 128
  they agree at +4.60, +4.58 and +4.60, and the two pairs involving Midtone track each other within
  0.6 of a level, with the Midtone-free pair the odd one out.

  **Group 3 shipped 2026-08-11.** The 30 measured curves are committed as `scripts/curves/` and
  generated into `CameraLookToneCurves`; `CameraLookToneComposite` applies the composition rules and
  `CameraLookCurveView` draws the result against the identity diagonal, values on hover. Two things
  fell out of building it that the measurement had not:

  - **The brightest level every run reported was junk** — it is where the reference's cumulative
    histogram reaches 1.0, so it matches the brightest *pixel* rather than a populated level.
    Invisible in the peak-deviation numbers each run was read on, and yet it was the dominant error
    in everything downstream: resampling the table costs 1.8 levels with it dropped and 8.2 with it
    kept. See `scripts/README.md` "The brightest level the matcher reports is junk".
  - **The "no frame carries both Gradation and the tone dials" claim above now has evidence**, where
    before it was an argument from which control lives in which Picture Mode. Across the 154 distinct
    maker-note signatures in `CameraLookFixture.json`, 29 move a tone dial and 3 set a non-Normal
    Gradation, and none do both.

  Contrast moved into group 3 as decided, so it is no longer a slider row — except when the camera
  ignored it, where it is shown as "unused", because the point there is that the number in the file
  is not what the photograph got.

  **Groups 4 and 5 shipped 2026-08-11 too**, and were the small ones the plan expected: sharpness
  and saturation as slider rows, grain, shading and the stacked art-filter records as finish rows.
  One thing fell out of building them. A stacked effect is either recorded or it is not, so a value
  column reading "on" beside it restated the presence of the row — those rows now carry the name
  alone, drawn as the statement it is rather than as a label waiting for a number.

  Group 6 remains. The groups below are the original plan; they held up in implementation, so
  they stand as written for the remaining work.

  `Tests/SwiftSelectTests/Fixtures/CameraLookFixture.json` holds
  154 frames shot 2026-08-07 to 2026-08-09, one per distinct maker-note signature, giving 146
  distinct look strings with every branch of the parser represented by at least one real frame.
  The longest is 111 characters, comfortably inside the 256-character IPTC IIM cap.

  **Prerequisite: done, 2026-08-09.** `look(from:)` used to parse and format in a single pass, so
  the typed values existed only as locals inside the segment builders and a view would have had to
  re-parse this app's own output to draw a wheel. `CameraLookParsing.parse(from:)` now returns a
  `CameraLook` value type and `look(from:)` is `parse(from:)?.summary ?? ""`. The fixture is what
  made the refactor provable: `CameraLookFixtureTests` agreed byte-for-byte on all 154 frames
  across the change. A view can now read `hueSliders`, `toneLevels`, `colorCreator` and the rest as
  values, and `isModeOnly` distinguishes a bare mode name from a look carrying readings.

  Element groups, by what varies together rather than by which tag supplied it:
  1. **Identity** — mode/profile name. Exactly one, always present, and it selects group 2. *Done.*
  2. **Colour rendering** — the hero graphic, and the only *mutually exclusive* group: 12-spoke
     profile wheel, 30-stop Colour Creator ring, 18-stop Partial Color ring, monochrome filter and
     tint, or nothing at all. That exclusivity is what makes one large graphic viable rather than a
     stack of widgets. *Done*, though the profile wheel became a saturation disc rather than a ring
     — see §1 for why radius and saturation both carry the value.
  3. **Tonal response** — `ToneLevel`, `Gradation`, `PictureModeEffect` and contrast all bend the
     same curve, so they compose into one drawn curve rather than sitting beside each other. *Done.*
  4. **Sliders** — sharpness and saturation. Contrast started here and moved to group 3 (above): it
     reads like a slider in the menu, but it is a tone curve, and drawing it apart from the other
     tone controls would misrepresent the result. *Done*, with contrast still appearing here as
     "unused" where the camera ignored it — the point in that case being that the number in the file
     is not what the photograph got.
  5. **Finish** — grain, vignetting, the stacked art-filter `fx` records. *Done.*
  6. **Provenance** — which B&W route supplied filter/tint, and the ORF/JPEG divergence.
     Diagnostic; collapsed by default. *The only group not built.* Note that
     `CameraLookRendering.merged` deliberately discards which route supplied a filter or tint, since
     they mean the same thing to the eye — so this group needs that provenance carried alongside
     rather than recovered, and that is a change to the rendering type, not just a new view.

  Two things fall out of the groups. B&W filter and tint reach group 2 by three mutually exclusive
  routes with three different numberings, and the parser must keep those strictly apart — but they
  mean the same thing to the eye, so the view should merge them: the separation is a file-format
  concern, not a display concern. And the three rings share one geometry — a hue circle with the
  measured stop positions marked — so the ring itself is one component.

  What they do *not* share is arity, and `CameraLook` already shows it: `hueSliders` is twelve
  simultaneous values, one per spoke, while `partialColor` and `colorCreator` are each a single
  selected stop. So the ring takes one of two value renderers — a per-spoke magnitude around the
  circle, or a marker plus its band — rather than being parameterised by stop count alone.

  All three rings are now measured off real frames (2026-08-09) — see `scripts/README.md` under
  `make-hue-wheel.py`. Two results bear directly on how to draw them. The twelve Colour Profile
  spokes are *not* evenly spaced: gaps run 11.7 to 44.1 degrees, spaced perceptually rather than
  geometrically, so the wheel wants the measured centres and not twelve at 30. And Partial Color has
  a real band to draw rather than a marker: types I and III share a 62-70 degree band and differ
  only at the shoulders (III's 90-to-10% edge is 4-14 degrees against I's 18-21), while II is that
  same band sitting on a 16-20% floor of retained chroma across the rest of the wheel.

- **Applying a camera look through Apple's RAW engine.** After the visualiser, not before.
  `RawDevelopService` renders at `CIRAWFilter`'s defaults deliberately (Apple's engine on the file
  as the camera recorded it), but the filter also exposes `boostAmount` — how much of Apple's own
  tone rendering to apply, where 0 gives a flat linear render — along with `contrastAmount`,
  `sharpnessAmount`, the neutral/white-balance controls, and `linearSpaceFilter`, which injects an
  arbitrary `CIFilter` chain in linear space before the output colour-space conversion. That last
  one is where a grade would belong.

  Apple's pipeline does not read Olympus maker notes, which is exactly why an ORF renders as
  Natural, so none of this is automatic: the look would have to be implemented, and a faithful
  reproduction of an art filter is not realistic. Monochrome is the one cheap case — a contrast
  filter plus toning is ordinary darkroom physics rather than a proprietary curve, and both values
  are already parsed for all three routes.

  If built, it must be an opt-in second path. The existing develop route's value is that it is
  Apple's rendering and nothing else.

- **Request downloadable RAW resources before developing.** Waiting on an Xcode-beta whose SDK
  matches macOS/iOS 27.3. From macOS 27 beta 3 (release note 190766743), `CIRAWFilter` relies on
  per-camera resources that are not part of the OS. They arrive as MobileAssets under
  `/System/Library/AssetsV2/com_apple_MobileAsset_RawCamera_Camera/`, and on 2026-11-25 the OM-3
  (with the OM-1 II), X-T5 and Sony A7 III came from there, while the S9 and X-E4 were built in.
  Until a camera's asset has downloaded, a file reports only the OS's built-in decoders, which may
  lack `9` or report none, so routing (§5 "RAW develop") quietly picks a different branch or fails.
  The fix belongs in `RawDevelopService.develop`: when the probe shows no numbered decoder, or no
  `9`, call `downloadResources(timeout:)` and probe again. The methods exist at runtime on 27.3
  (`-downloadResourcesWithTimeout:completionHandler:` and
  `+downloadAllResourcesWithTimeout:completionHandler:`), but not in the Xcode-beta 27.0 headers, and
  the completion handler's signature is unconfirmed, so don't call them through the Objective-C
  runtime. The iPad is where it matters most: in the field it may have no network when the RAW is
  first opened.

## Deliberately out of scope (for now)

- Flickr/other upload pipelines — treat as a separate integration, not core scope.
- Anything the reference app hasn't shipped yet (see its own backlog) shouldn't be assumed as a
  requirement here — build the above first, then re-derive next steps from real usage.
