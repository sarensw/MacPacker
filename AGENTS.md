# Agent Guide

Instructions for AI coding agents. Humans: [CONTRIBUTING.md](CONTRIBUTING.md),
[AI_CONTRIBUTING.md](AI_CONTRIBUTING.md).

App logic is in the `Modules` Swift package; the Xcode project is the shell plus
a Finder and a Quick Look extension.

## Build & test

```bash
git submodule update --init --recursive   # required — the build fails without it
# the test archives, if you have access (the line above skips them)
git submodule update --init --checkout Modules/Tests/CoreTests/TestArchives
swift test --package-path Modules         # unit tests
xcodebuild -scheme MacPacker build        # app build; also extracts new UI strings
```

PR CI runs both: `swift test` on the package, and an unsigned `xcodebuild
build` of the `MacPacker` and `MacPacker Store` schemes.

Without the test archives, as in a fork PR, `swift test` skips the suites that
need them and runs the rest, `SmokeArchiveTests` included. The maintainer runs
them all before merging.

Each app build then runs `scripts/check-architectures.sh` as a post-build hook,
so a bundled Mach-O missing its `arm64` or `x86_64` slice fails the pull
request. Locally on Apple silicon, pass `--arm64-only` — a Debug build there is
`arm64`-only under `ONLY_ACTIVE_ARCH`. On an Intel Mac that same setting makes
Debug `x86_64`-only, so check a Release build instead.

`MacPacker.xctestplan` runs the XCUITest target only, outside PR CI.

## Rules

**Never set the version.** `Config/Version.xcconfig` stays at
`MARKETING_VERSION = 0.0.0-dev`; CI sets the real one at tag time. Never edit
`MARKETING_VERSION` or `CURRENT_PROJECT_VERSION`, in any branch, including "for
version X". Naming a version in a changelog entry or commit message is fine.

**Vendored submodules stay pristine.** `Modules/Sources/CSevenZip/vendor/7zip`
tracks upstream unmodified. Fix in the bridging layer or in MacPacker code.

**New UI strings: an id with its English and a comment.**
`MacPacker/Localizable.xcstrings`, which the Finder and Quick Look extensions
share, is keyed by
hand-named ids that the code reads through the symbols Xcode generates
(`Text(.archiveSaveFormat)`, `String(localized: .commonCompressTo(name))`).
Literal keys (`Text("…")`) don't belong in it. Add a new string as an entry with
`"extractionState": "manual"`, its `en` value and a `comment` — the only context
a translator gets — then run `scripts/restore-manual-extraction-state.sh` to put
the catalog back in order. Write no other language: POEditor fills them, and
until it has, those languages show the raw id, so the round trip comes before a
release. `MacPacker/LeanBytes.xcstrings` is not in POEditor: fill every app
language yourself.

The packages have no catalog of their own: they read the same one by id,
`String(localized: "archiveStatusLoading", defaultValue: "Loading", bundle: .main)`,
as Xcode generates no symbols for them. `Bundle.main` is the app or the
extension running the code; `defaultValue` is the English where a language has
no value yet, and in `swift test`. `StringCatalogTests` checks every id is in the
catalog.

**Bug fixes start with a failing test** in `Modules/Tests/CoreTests`.

**Archive fixtures live in the `MacPacker-TestArchives` submodule**, never in
this repository; only `Modules/Tests/CoreTests/SmokeArchives` does, a few
formats every clone tests. Tests reach the submodule with
`subdirectory: "TestArchives"`, and a suite that needs it is marked
`@Suite(.enabled(if: testArchivesAvailable))`. Do not synthesize a substitute
in the test — the quirk under fix is usually what a synthetic archive lacks.
Order: PR the archive to MacPacker-TestArchives, wait for merge, bump the
submodule pointer here, then the fix. If you can't open a pull request there,
attach the archive, or the script that builds it, to the issue or the pull
request and write the test against its path; the maintainer adds it. Never
contribute archives holding third-party or personal content.

**Link the issue when one exists** in the PR body (`Closes #123`). Do not open
an issue solely to have something to link.

## Changelog

User-visible changes need an entry in `Config/products/macpacker.json` under
`changelog.versions[]`. There is no separate CHANGELOG file.

```jsonc
{
  "version": "0.20.0",
  "items": [
    {
      "type": "fix",              // feat | fix | core | lang
      "highlight": true,          // optional: listed on the welcome window
      "title": { "en": "…", "de": "…", /* every language in the file */ },
      "issues": ["170"]           // the issue, or this PR's own number
    }
  ]
}
```

**Never pick a version number.** Versions run newest first; add to the first
block unless it is already tagged (`git tag --list "v0.20.0"` — beta tags do not
count). If tagged, write the full item into the PR body instead and say a new
block is needed.

**`issues` is never empty.** Prefer the issue, so readers land on the report in
a user's own words; otherwise this PR's own number, which shares GitHub's
numbering. That number exists only after the PR is open — add it in a second
push. Never guess one.

**Titles: customer-facing, under ~50 characters.** What changed for the user,
not how it was built.

- Yes: `Extract-to-folder ignores extension case`
- No: `Normalize archive extension casing in ExtractDestinationResolver`

**Translate into every language already in the file**, not a fixed list.
Translate meaning, not wording; keep each roughly as short as the English.
`MacPacker` and format names (`zip`, `7z`) stay untranslated. macOS features
take the name Apple gives them in that language: Quick Look is `Übersicht` in
German and `Rychlý náhled` in Czech, while `Finder` stays `Finder`. A language
macOS isn't translated into keeps the English name. Get the English approved
first.

## Conventions

- Commit and PR titles: `feat:`, `fix:`, `core:`, `lang:`, `docs:`, `ci:`,
  `refactor:` — the changelog `type` set.
- No `Co-Authored-By` trailers for AI tools.
- Never commit `Config/SigningOverride.xcconfig` (gitignored).
