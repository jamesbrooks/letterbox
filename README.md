# Letterbox

![Letterbox showing a conversation in the unified inbox](docs/images/screenshot.png)

![The same view in the Midnight, Ember, Moss and Plum themes](docs/images/themes.png)

A bespoke mail client for macOS. It shows two Gmail-backed accounts in one inbox and is set up through a TOML file.

It stays light. With both accounts loaded it idles at ~70 MB of memory and averages ~0.3% CPU. Mail.app on the same two accounts used ~940 MB and ~2% CPU.

- One unified inbox and Sent folder across both accounts, with per-account labels
- Reads mail through the Gmail API, with a local cache and push updates through Pub/Sub
- Conversation view that follows Mail's dark-mode colours
- Compose, reply and forward with rich text, attachments, Gmail drafts and Undo Send
- Sends through Gmail or any SMTP server, and replies from whichever catch-all alias the mail came to
- Search across the local cache, with older results fetched from Gmail
- Mail.app keyboard shortcuts, which you can rebind
- Themes and settings in plain TOML files that reload as you save them

## Build

You need Xcode and [mise](https://mise.jdx.dev). mise installs XcodeGen, which generates the Xcode project.

```sh
mise trust && mise install
cp Config/Local.xcconfig.example Config/Local.xcconfig   # set GOOGLE_CLIENT_ID
mise exec -- xcodegen generate
open Letterbox.xcodeproj                                  # run the LetterboxMac scheme
```

The OAuth client ID comes from a Google Cloud project. [docs/setup/google-cloud.md](docs/setup/google-cloud.md) walks through creating one.

Debug builds take a `--demo` argument, which runs the app against a fake Gmail server with made-up mail. Nothing touches a real mailbox.

To run the tests:

```sh
(cd Packages/LetterboxCore && swift test)
xcodebuild -project Letterbox.xcodeproj -scheme LetterboxMac -derivedDataPath build/dd test
```

`scripts/release.sh` builds a signed Release copy and installs it in `/Applications`. Pass `--notarize` for a build that runs on other Macs.

## Configuration

Letterbox keeps its settings in iCloud Drive, in `Letterbox/config.toml`, with themes in `Letterbox/themes/`. It writes a starter config and the built-in themes on first launch, and reloads them whenever a file changes. If a file has an error, a banner shows the file and line.

```toml
theme = "baseline"            # a file in themes/: baseline, slate, ember, midnight, moss, plum

[sync]
recent_messages = 1500        # per account, kept locally
poll_minutes = 5              # fallback behind push
body_cache_mb = 200

[push]
enabled = true
gcp_project = "my-project"    # Google Cloud project that owns the Pub/Sub topic

[contacts]
apple_contacts = false
work_directory = true         # suggest people from the Google Workspace directory

[[accounts]]
id = "personal"
name = "Personal"
gmail = "me@gmail.com"
notifications = true

  [[accounts.identities]]
  address = "me@example.com"
  name = "Me"
  default = true
  catch_all_domain = "example.com"   # reply from the alias the mail was sent to
  send_via = "mysmtp"                # "gmail", or the name of an [smtp.*] table
  save_to_sent = true                # put a copy in Gmail's Sent folder

[smtp.mysmtp]
host = "smtp.example.com"
port = 465
security = "tls"
username = "me@example.com"
# the password goes in the Keychain through Settings > Outgoing mail

[compose]
undo_send_seconds = 5

[reader]
newest_first = false          # list a conversation's oldest message first, like Mail
load_remote_images = true

[shortcuts]
archive = "ctrl+cmd+a"

[macos]
# override any top-level key on one platform, e.g. theme = "slate"
```

Add one `[[accounts]]` block per Gmail account, and one `[[accounts.identities]]` block for each address you send from.

Shortcuts use the names `archive`, `delete`, `flag`, `toggle_read`, `get_new_mail`, `new_message`, `reply`, `reply_all`, `forward`, `search`, `toggle_sidebar` and `filter_unread`. A value is a key with modifiers joined by `+`, such as `shift+cmd+l`. The modifiers are `cmd`, `shift`, `opt` and `ctrl`.

A theme is a flat list of colours. To make your own, copy one of the files in `themes/`, change the colours, and set `theme` to the new file's name.

## More

- [Design](docs/plans/2026-12-14-letterbox-design.md) and [decisions](docs/decisions.md)
- [Status and setup checklist](docs/STATUS.md)
