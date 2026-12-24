# Letterbox

![Letterbox showing a conversation in the unified inbox](.github/screenshot.png)

A bespoke mail client for macOS, with a companion iPhone app. It puts one or more Gmail accounts in a single inbox and is set up through a TOML file.

It stays light. With two accounts loaded it idles at ~70 MB of memory and averages ~0.3% CPU. Mail.app on the same two accounts used ~940 MB and ~2% CPU.

- One unified inbox and Sent folder across all your accounts, with per-account labels and unread counts
- Favourites and combined folders in the sidebar, which can merge labels from several accounts
- Reads mail through the Gmail API, with a local cache and push updates through Pub/Sub
- Conversation view that follows Mail's dark-mode colours
- Compose, reply and forward with rich text, attachments, Gmail drafts and Undo Send
- Sends through Gmail or any SMTP server, and replies from whichever catch-all alias the mail came to
- Search across the local cache, with older results fetched from Gmail, and ⌘F to find text in a conversation
- Mail.app keyboard shortcuts, which you can rebind
- Themes and settings in plain TOML files that reload as you save them
- An iPhone app for reading and triaging mail, sharing the same config, with an app badge kept current by a small push relay

## Build

You need Xcode and [mise](https://mise.jdx.dev). mise installs XcodeGen, which generates the Xcode project.

```sh
mise trust && mise install
cp Config/Local.xcconfig.example Config/Local.xcconfig   # set GOOGLE_CLIENT_ID
mise exec -- xcodegen generate
open Letterbox.xcodeproj                                  # run the LetterboxMac or LetterboxiOS scheme
```

The OAuth client ID comes from a Google Cloud project. [SETUP.md](SETUP.md) walks through creating one.

Debug builds take a `--demo` argument, which runs the app against a fake Gmail server with made-up mail. Nothing touches a real mailbox.

To run the tests:

```sh
(cd Packages/LetterboxCore && swift test)
xcodebuild -project Letterbox.xcodeproj -scheme LetterboxMac -derivedDataPath build/dd test
```

`scripts/release.sh` builds a signed Release copy from a cache and installs it in `/Applications`, restarting Letterbox if it was running. Pass `--notarize` for a full, notarized build that runs on other Macs.

`scripts/install-ios.sh` is the iPhone's counterpart: it builds a development-signed Release copy from a cache and installs it on the paired iPhone over cable or Wi-Fi, keeping the app's data. It finds the phone by itself (the one that already has Letterbox if several are paired); `--device` picks another, and `--launch` opens the app afterwards. The phone needs Developer Mode on.

The iPhone badge comes from the push relay in [Relay/](Relay/README.md), a Cloudflare Worker that turns Gmail's Pub/Sub notices into APNs pushes. The Mac app doesn't need it.

## Command line

`letterbox` searches and reads mail from a terminal, so scripts and coding agents can use it. It can't send or change anything, and it works with the app closed. It prints JSON.

```sh
letterbox accounts
letterbox search "from:sam@example.net tiles"            # recent mail, from the local cache
letterbox search "from:sam@example.net tiles" --remote   # all mail
letterbox show personal/18c1                             # one message, with its attachments listed
letterbox thread personal/18c0
letterbox attachment personal/18c1 --out ~/Downloads
```

`scripts/release.sh` installs it in `~/.local/bin` along with the app, and `scripts/install-cli.sh` installs it alone. The app has to be in `/Applications` and signed in. `letterbox help` has more search examples. macOS asks for Keychain access the first time the command reads each account's sign-in; choose Always Allow.

## Configuration

Letterbox keeps its settings in iCloud Drive, in `Letterbox/config.toml`, with themes in `Letterbox/themes/`. It writes a starter config and the built-in themes on first launch, and reloads them whenever a file changes. If a file has an error, a banner shows the file and line.

```toml
theme = "baseline"            # a file in themes/: baseline, slate, ember, midnight, moss, plum, paper

[sync]
recent_messages = 1500        # per account, kept locally
poll_minutes = 5              # fallback behind push
body_cache_mb = 200

[push]
enabled = true
gcp_project = "my-project"    # Google Cloud project that owns the Pub/Sub topic
# relay_url = "https://letterbox-relay.example.workers.dev"   # iPhone badge pushes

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

[codes]
fill_panel = true             # Mac: a pill offers to type a new sign-in code into the app in front

[shortcuts]
archive = "ctrl+cmd+a"

[sidebar]
favourites = ["inbox", "Receipts", "sent", "drafts", "flagged"]   # the top group, in this order

[[sidebar.folders]]
name = "Receipts"
icon = "doc.text"                                   # any SF Symbol
labels = ["personal:Receipts", "personal:Invoices"] # account id, a colon, then the Gmail label

[macos]
# override any top-level key on one platform, e.g. theme = "slate"

[ios]
# the same, for the iPhone
```

Add one `[[accounts]]` block per Gmail account, and one `[[accounts.identities]]` block for each address you send from.

The sidebar lists Inbox, Sent, Drafts and Flagged by default. `[[sidebar.folders]]` adds a folder that shows one or more labels together, from any account, and `favourites` sets the order of that top group.

Shortcuts use the names `archive`, `delete`, `flag`, `toggle_read`, `get_new_mail`, `new_message`, `reply`, `reply_all`, `forward`, `search`, `find`, `toggle_sidebar` and `filter_unread`. A value is a key with modifiers joined by `+`, such as `shift+cmd+l`. The modifiers are `cmd`, `shift`, `opt` and `ctrl`.

The first time you click Fill on the sign-in code pill, macOS asks to give Letterbox Accessibility access, which it needs to type the code; until then Fill copies the code instead.

A theme is a flat list of colours. To make your own, copy one of the files in `themes/`, change the colours, and set `theme` to the new file's name.

