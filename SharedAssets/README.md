# SharedAssets

Binary assets that iOS and Android ship from **one copy on disk**. Nothing here
is generated; edits are deliberate and both platforms see them at the same time.

## `fonts/`

An Android **resource root**, so it may only contain resource-legal directories
— today just `font/`. License texts and this README live outside it for that
reason (`SharedAssets/font-licenses/`), because AGP rejects unknown folders and
loose files inside a `res` root.

How each platform consumes it:

- **Android** — `android/design` and `android/terminal` add
  `res.directories.add(rootProject.file("../SharedAssets/fonts").path)`, so
  every file becomes `R.font.<filename>`. That is why the filenames are
  lowercase `[a-z0-9_]`: Android resource names have no other legal form.
- **iOS** — each `.ttf` is a file reference in `Tessera.xcodeproj` on the app
  target's *Copy Bundle Resources* phase, which flattens them into the bundle
  root where `registerEmbeddedFonts()` (`Tessera/Design/Typography.swift`)
  registers them with CoreText at launch. iOS resolves a face by its
  **PostScript name**, baked into the file, so the Android-shaped filenames
  cost nothing there.

## `font-licenses/`

The license text for every family in `fonts/font/`. Both platforms ship these:
iOS reproduces them in `Tessera/Resources/ThirdPartyNotices.txt` (a bundle
resource), and `android/app` packs this directory itself as an assets source
directory, so the APK carries the licenses the OFL and the Ubuntu Font Licence
require to travel with the font. A new family's license lands in the APK the
moment its file lands here — there is no second list to update.

## Adding a family

Drop the static regular `.ttf` in `fonts/font/`, add its license to
`font-licenses/`, append the notice to `Tessera/Resources/ThirdPartyNotices.txt`,
append a row to the table below, then add the entry to **both** catalogs —
`Tessera/Design/TerminalFontCatalog.swift` and
`android/design/.../TerminalFontCatalog.kt` — and add the `.ttf` to the app
target's *Copy Bundle Resources* phase in `Tessera.xcodeproj`. The unit tests on
each side pin the id list against the same literal, so a half-finished addition
fails rather than shipping a font one platform cannot select.

### Terminal font families

Regular weight only, matching what the terminal has always shipped: SwiftTerm
derives bold/italic through font-descriptor traits and the Termux renderer
through `Paint` faux-bold/skew, so neither needs a second file. Every face below
is fixed-pitch and carries U+2500 box drawing, which is what makes a font usable
for a TUI.

| File | Family | PostScript name | Version | License | Upstream |
| --- | --- | --- | --- | --- | --- |
| `jetbrains_mono.ttf` | JetBrains Mono | `JetBrainsMono-Regular` | 2.304 | OFL 1.1 | <https://github.com/JetBrains/JetBrainsMono> |
| `fira_code.ttf` | Fira Code | `FiraCode-Regular` | 6.002 | OFL 1.1 | <https://github.com/tonsky/FiraCode> |
| `hack.ttf` | Hack | `Hack-Regular` | 3.003 | MIT + Bitstream Vera | <https://github.com/source-foundry/Hack> |
| `cascadia_mono.ttf` | Cascadia Mono | `CascadiaMono-Regular` | 2407.024 | OFL 1.1 | <https://github.com/microsoft/cascadia-code> |
| `ibm_plex_mono.ttf` | IBM Plex Mono | `IBMPlexMono-Regular` | 2.3 | OFL 1.1 | <https://github.com/IBM/plex> |
| `source_code_pro.ttf` | Source Code Pro | `SourceCodePro-Regular` | 2.042 | OFL 1.1 | <https://github.com/adobe-fonts/source-code-pro> |
| `inconsolata.ttf` | Inconsolata | `Inconsolata-Regular` | 3.000 | OFL 1.1 | <https://github.com/googlefonts/Inconsolata> |
| `ubuntu_mono.ttf` | Ubuntu Mono | `UbuntuMono-Regular` | 0.80 | Ubuntu Font Licence 1.0 | <https://design.ubuntu.com/font> |
| `dejavu_sans_mono.ttf` | DejaVu Sans Mono | `DejaVuSansMono` | 2.37 | Bitstream Vera + Public Domain | <https://github.com/dejavu-fonts/dejavu-fonts> |
| `geist_mono.ttf` | Geist Mono | `GeistMono-Regular` | 1.700 | OFL 1.1 | <https://github.com/vercel/geist-font> |

All ten permit embedding and redistribution inside an application. None require
attribution in the UI, but all of them require the license text to accompany the
font, which is what `ThirdPartyNotices.txt` (iOS) and the packed
`font-licenses/` assets (Android) satisfy.

The picker also offers **System** — `UIFont.monospacedSystemFont` (SF Mono) on
iOS, `Typeface.MONOSPACE` on Android. It bundles nothing and follows whatever
the OS ships.

### Terminal symbols fallback

| File | Face | PostScript name | Version | License | Upstream |
| --- | --- | --- | --- | --- | --- |
| `symbols_nerd_font_mono.ttf` | Symbols Nerd Font Mono | `SymbolsNFM` | 3.5.1 | MIT; aggregated icon-set licenses | <https://github.com/ryanoasis/nerd-fonts> |

This is a fallback, not a selectable family: keep it out of both catalogs and
their persisted id lists. The release file is unmodified (SHA-256
`fe471e538392f51910faab985fa8e192a39dd3426125edd15b71b3680df0e749`).
It is supplied directly to terminal views, never installed in a font cascade.
The settings picker and its ordinary text previews keep the existing fonts.

The shared rule below is implemented by `TerminalSymbolFallback` in SwiftTerm
and Android. These constant names and values match on both sides:

| Start constant | End constant | Inclusive range |
| --- | --- | --- |
| `PRIVATE_USE_BMP_START` | `PRIVATE_USE_BMP_END` | U+E000–U+F8FF |
| `PRIVATE_USE_PLANE_15_START` | `PRIVATE_USE_PLANE_15_END` | U+F0000–U+FFFFD |
| `PRIVATE_USE_PLANE_16_START` | `PRIVATE_USE_PLANE_16_END` | U+100000–U+10FFFD |
| `SEPARATOR_START` | `SEPARATOR_END` | U+E0B0–U+E0D7 |

`shouldSubstitute(codePoint, scalarCount, ownFaceHasGlyph, symbolsFaceHasGlyph)`
uses the symbols face only when the cell contains exactly one Unicode scalar
in a private-use range, missing from the selected face **in the cell's style**,
when the symbols face itself has a glyph. Check
face coverage, not fallback-chain coverage: STIX's private-use math glyphs,
legacy emoji mappings and LastResort must not claim these cells. A selected
face's own powerline glyphs always win. Every other character follows the old
resolution path, including all fourteen ordinary characters in SymbolsNFM:
U+23FB–U+23FE, U+2630, U+2665, U+26A1, U+276C–U+2771 and U+2B58.
Combining marks, joiners and variation selectors disable substitution for the
whole cell, which retains its original font attributes. Neither emulator's
cell-width tables change. A missing symbols typeface disables the Android
feature; its loader logs the first failure once and the terminal keeps drawing.

Normalize the supplied symbols face to the terminal's point size and cache each
glyph's advance and tight outline bounds, excluding off-curve control points.
Apple uses `CTFontCreatePathForGlyph(...).boundingBoxOfPath`; Android uses
`Paint.getTextPath` and `Path.approximate(0.001)` (flipping y), with source-pixel
approximation error far below the separator bleed. Coordinates
below use x right and y up from the baseline; ascent and descent are positive.

`SEPARATOR_BLEED_DEVICE_PIXELS = 0.5` on both platforms. Apple divides by the
backing scale to obtain drawing units; Android's canvas already uses pixels.

- **Separators:** map the glyph's ink bounds non-uniformly onto the occupied
  cell rectangle, expanded by `bleed` on every side:
  `scaleX = (columns × cellWidth + 2 × bleed) / (inkMaxX − inkMinX)`,
  `offsetX = −bleed − inkMinX × scaleX`,
  `scaleY = (cellHeight + 2 × bleed) / (inkMaxY − inkMinY)`,
  `baseline = −bleed − inkMinY × scaleY` up from the row bottom. Empty or
  degenerate ink falls back to the design box `0…advance, −descent…ascent`
  fitted to the cell without bleed. Clip separator drawing to the occupied cell
  rectangle: the oversize fit removes seams inside it and never paints a neighbor.
  CoreGraphics and Android clip only this glyph; Metal crops its quad and UVs.
- **Other icons**, including U+E0A0–U+E0A3: allowed width is the occupied cells,
  plus one cell when the visually following cell exists on the same row and is empty or a
  space without attached marks. Shaping placeholders for box/block glyphs, Kitty
  placeholders, and image-covered cells are occupied; their source-cell and
  physical drawing positions remain protected in RTL rows. Background color
  does not matter. Set
  `boxMinX = min(0, inkMinX)`, `boxMaxX = max(advance, inkMaxX)`,
  `scale = min(1, allowedWidth / (boxMaxX − boxMinX))` and
  `offsetX = −boxMinX × scale`. Empty ink uses `0…advance`. Scale uniformly;
  keep the design box's vertical centre on the row centre, with baseline
  `(cellHeight − (ascent − descent) × scale) / 2`. Do not add a vertical-fit limit.

Keep foreground, dim/inverse, selection, cursor and terminal decoration
behavior. Cell bold/italic styles must not embolden or skew substituted symbols.
CoreGraphics keeps the original paragraph intact; Metal retains its original
style boundaries and native positions for ordinary text. Apple maps source
grapheme ranges into that renderer's visual cell order before fitting; separate
combining glyphs do not add cells. Each separator has its own cell clip, including
adjacent separators with otherwise identical attributes. Android's logical and
visual cell order coincide. Cached transformed
fonts and typed offsets serve both paths and cursor drawing. Native carets
reuse the latest resolved row fit, including its visual blank-neighbor decision;
Metal reads the fit from its cached row data. Cursor colors stay independent. Fitted Apple glyphs keep fractional positioning without quantization or font smoothing
that would expand the ink; Android disables symbol hinting and uses subpixel
positioning so the outline bounds match the fit. Android uses
cached advances and canvas transforms. Android keeps ordinary-only rows on the
original path. From the first substituted symbol in an affected row, it finishes
backgrounds, then paints symbol and ordinary foregrounds once in logical order.
Following ordinary ink stays above the borrowed symbol, and following blank
backgrounds cannot erase it. Cursors stay at their logical place in that order;
only a block cursor's own symbol foreground needs a clipped inverted redraw.
There is no following-row or cursor-clip replay. Reused row descriptors allocate
only when their capacity grows.
`SYMBOL_CACHE_CAPACITY = 1024` bounds content-dependent symbol coverage, ink,
derived-font, shaping and raster metadata on both platforms. A miss at capacity
clears the corresponding cache; hits allocate nothing. This budget covers a
large icon-heavy screen without retaining an entire PUA alphabet. Apple copies
the selected face's character set once per face. Coverage and ink caches reset
with the selected or symbols face. Native caret reuse retains just one row and
checks its cells, complex characters, columns, cell size and device scale. Apple caches whole rows, so a neighbor change refits the preceding icon. A fitted symbol
carries its cached transform identity into separate Metal shape, scaled-font
and raster caches; ordinary keys never read or hash matrices. Ordinary Metal
glyph/custom-glyph dictionaries retain their original atlas-driven lifetime;
only symbol metadata uses the symbol budget. Symbol raster entries are cleared
whenever either atlas grows or reuses its regions. Row signatures
include a font generation. Android recomputes neighbor availability each draw
and reuses its deferred-row arrays.
