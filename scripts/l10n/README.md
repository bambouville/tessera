# Localization

Tessera ships English plus French, German, Spanish, Japanese, Simplified
Chinese, and Traditional Chinese. There is no in-app language picker: iOS
matches the device language against the app's declared localizations and falls
back to English when nothing matches. Users override per app in
**Settings → Tessera → Language**, which iOS offers for free once the
localizations are declared.

Regional variants resolve through Apple's own language matching, so declaring
the base language is enough — Quebec French (`fr-CA`) gets `fr`, Austrian
German (`de-AT`) gets `de`, Mexican Spanish (`es-MX`) gets `es`. Chinese is the
exception: script matters more than region, so `zh-Hans` and `zh-Hant` are
declared separately and Hong Kong (`zh-HK`) resolves to `zh-Hant`. These are
not transliterations of each other — they use different vocabulary
(终端/终端機, 密钥/金鑰, 端口/埠).

## Layout

- `Tessera/Localizable.xcstrings` — the generated String Catalog. **Do not edit
  by hand**; it is rebuilt from the sources below.
- `Tessera/InfoPlist.xcstrings` — permission prompts. Hand-maintained, since
  those strings come from build settings rather than Swift.
- `l10n/strings/*.json` — simple strings, keyed by the English source.
- `l10n/plurals/*.json` — strings that vary by one count.
- `l10n/subs/*.json` — strings that vary by more than one count independently.

Each directory holds batch files split by feature area, so each batch stays
reviewable on its own. The builder merges a directory's batches and fails on a
key that appears in two of them. Every entry keeps all languages side by side
under one English key, so a key can never drift out of sync between languages.

## Regenerating the catalog

Extraction happens during a build. `xcodebuild` writes the extracted corpus to
per-file `.stringsdata` but never syncs it back into `.xcstrings` — only the
Xcode IDE does that — so the catalog is rebuilt from that output:

```sh
xcodebuild -project Tessera.xcodeproj -scheme Tessera \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath build/DD build
python3 scripts/l10n/build-catalog.py            # rebuild the catalog
python3 scripts/l10n/build-catalog.py --missing  # list untranslated keys
```

Both runs rewrite the catalog. With no extraction output under the derived data
they stop instead, since every key would read as gone. To read another build,
set `TESSERA_L10N_DERIVED_DATA` to its `-derivedDataPath`.

Our packages (`Packages/TesseraCore` and `Packages/TmuxControl`) declare
`defaultLocalization: "en"` so Xcode extracts their strings too. Package code
that shows text in the app uses `String(localized: …, bundle: .main)` to resolve
against the app catalog. A package without `defaultLocalization` contributes
nothing to extraction: its translations show up as `[stale]` and its strings
ship untranslated.

A string with no translation for a language is simply omitted for that
language, so the app falls back to English rather than rendering blank.

## Adding user-facing copy

Literals reach the catalog only through a localizable type. In Swift that means
`Text("…")`, or `String(localized:)` when a `String` has to come back out.

The shared components in `Tessera/Design/Components/` take `LocalizedStringKey`
for exactly this reason — a component that took `String` and rendered
`Text(someString)` would silently opt every one of its call sites out of
translation, because `Text(String)` does not localize.

Anything that is **not** prose must say so explicitly, or it lands in the
catalog as a key a translator can only copy back unchanged:

- `Text(verbatim:)` for glyphs, separators, and strings that only join
  already-localized pieces.
- `Tag(verbatim:)` for data — key algorithms, key names, host addresses.
- `showToast(verbatim:)` for text that is already resolved, such as a thrown
  error's `localizedDescription`.

Debug harnesses and `#Preview` blocks use `Text(verbatim:)` throughout: that
copy is sample terminal output and instrument readouts, it never ships, and
translating it would be meaningless.

## Conventions

- **Technical terms stay English.** Protocol and tool names (SSH, Mosh, tmux,
  Tessera) are never translated, and neither is the terminal jargon developers
  actually use in each language — host, port, key, fingerprint. Surrounding
  prose is fully translated.
- **English follows Apple capitalization.** Use Title Case for buttons, menu
  items, navigation/page/sheet/popover titles, tabs, sidebar items, toolbar
  labels, segmented controls, picker options, section headers, settings rows,
  toggle labels, alert titles, context menus, swipe actions, keyboard-shortcut
  discoverability titles, and button accessibility labels. Capitalize each word
  except articles, coordinating conjunctions, and prepositions of four letters
  or fewer, unless first or last (for example, “Send to Lead”, “Open in
  Artifacts”, “Reveal in Files”). Use sentence case for descriptions, footers,
  explanations, status lines, empty states, placeholders, errors, alert
  messages, toasts, onboarding body text, accessibility hints, and values.
- **Translations follow their language's conventions.** French and Spanish
  capitalize the first letter and proper nouns for both control titles and
  prose; they do not copy English Title Case (“Envoyer la révision”, “Mostrar
  en Archivos”). German capitalizes the first letter and all nouns. Japanese,
  Simplified Chinese, and Traditional Chinese have no case; preserve their
  copy except for embedded English names whose capitalization changes.
- **Preserve proper names and literal data.** Use SSH, Mosh, tmux (always
  lowercase), Tessera, Claude Code, Codex, OpenCode, Kimi, Pi, iPad, iPhone,
  Mac, Liquid Glass, Files, Artifacts, Agents, Tailscale, and GitHub. Do not
  recase commands, file names, paths, key types, identifiers, verbatim data,
  diagnostics, accessibility identifiers, preference keys, or harness-only
  copy. Classify each use by its UI role: a status such as “Needs you” and a
  section title such as “Needs You” may need separate source keys.
- **Never assemble a sentence from fragments.** Fragments inflect with tense,
  gender, and word order, and verb-final languages have nowhere to put a stem.
  Spell out each variant as a whole string and let the catalog vary it.
- **Diagnostics stay English.** The diagnostics log is written to be sent to
  the developer, so translating it would make reports harder to read.

When build extraction is unavailable, append a reviewed simple-string batch
without replacing existing catalog entries:

```sh
python3 scripts/l10n/build-catalog.py --append-strings l10n/strings/<batch>.json
```

New entries are marked manual. The next normal extracted rebuild still checks
that the source keys match; this mode is not extraction or translation proof.

To change plural variations for keys already in the catalog without new build
extraction, run `python3 scripts/l10n/build-catalog.py --refresh-plurals "<key>" [...]`.
This preserves other catalog entries and refuses new keys. Then run
`python3 scripts/l10n/check-translations.py --catalog-only`; a normal extracted
rebuild and full check remain required after the next coordinator build.
