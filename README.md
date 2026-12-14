# Letterbox

A personal, lean mail client for macOS (iOS later). One unified inbox across two Gmail-backed accounts, read through the Gmail API, with personal mail sent through Purelymail and copied into Gmail's Sent folder.

Not distributed through the App Store. Built for one person.

## Docs

- [Design](docs/plans/2026-12-14-letterbox-design.md): what we're building and how
- [Decisions](docs/decisions.md): why, and what was ruled out
- [Google Cloud setup](docs/setup/google-cloud.md)
- [Design files and themes](docs/design/)

## Status

See [docs/STATUS.md](docs/STATUS.md).

## Build and run

Tools come from mise (`.tool-versions` pins XcodeGen). The Xcode project is generated and not committed.

```sh
mise trust && mise install
cp Config/Local.xcconfig.example Config/Local.xcconfig   # then set GOOGLE_CLIENT_ID
mise exec -- xcodegen generate
open Letterbox.xcodeproj                                  # run the LetterboxMac scheme
```

### Demo mode

Debug builds accept `--demo`: the app runs on a fake Gmail server with about 1,500 made-up messages per account and an in-memory cache, so nothing touches the real mailboxes. In Xcode, add `--demo` under Scheme > Run > Arguments, or run the built app directly:

```sh
xcodebuild -project Letterbox.xcodeproj -scheme LetterboxMac -derivedDataPath build/dd build
build/dd/Build/Products/Debug/Letterbox.app/Contents/MacOS/Letterbox --demo
```

The `LETTERBOX_CONFIG_FOLDER` environment variable (Debug only) points the app at another config folder; the UI tests use it with the starter config.

### Tests

```sh
(cd Packages/LetterboxCore && swift test)                 # core unit tests, fakes only
xcodebuild -project Letterbox.xcodeproj -scheme LetterboxMac -derivedDataPath build/dd -jobs 4 test          # unit tests, a few seconds
xcodebuild -project Letterbox.xcodeproj -scheme LetterboxMacUITests -derivedDataPath build/dd -jobs 4 test   # UI tests, about a minute; quit any live Letterbox first
```

### Release

`scripts/release.sh` builds Release, signs it with the Apple Development identity for team Y5FXS63W8V and installs it as `/Applications/Letterbox.app` (quit a running copy first). That build runs on this Mac only. `--no-install` leaves it in `build/release/`, and `--adhoc` signs ad hoc.

`scripts/release.sh --notarize` is for running Letterbox on another Mac: it signs with Developer ID, notarizes and staples, and writes `Letterbox-<version>-<build>.zip` and `.dmg` to `build/release/`. It needs a Developer ID Application certificate and a notarytool profile called `letterbox-notary`, and stops with the fix if either is missing (see Optional in [docs/STATUS.md](docs/STATUS.md)).

To bump the version, edit `MARKETING_VERSION` (the version people see, such as `0.2`) and `CURRENT_PROJECT_VERSION` (a whole number that goes up with every release) in `project.yml`.
