# Splack

Slack and Google Chat in one native Mac app. Because I'm so sick of the extra features and ram that slack eats.

https://github.com/user-attachments/assets/5b4b7e44-460b-469a-a4b9-6eb2d0415ece


Was a fun experiment to try out [Blood](https://github.com/anomalyco/blood). It draws the window, lays out the messages and handles the keyboard. Full native ;) 

Jump between conversations with **⌘K**, follow a thread or send a reaction. **⌘.** hides both sidebars when you’d like a bit of peace.

**Early preview · Apple silicon · macOS 15 or later.** The video uses fictional conversations.

## Try it

1. [Download Splack 0.0.1 for Apple silicon](https://github.com/DreamyMemories/splack/releases/download/v0.0.1/Splack-0.0.1-macos-arm64.zip), unzip it and drag **Splack** to Applications. [Release notes](https://github.com/DreamyMemories/splack/releases/tag/v0.0.1) · [SHA-256 checksum](https://github.com/DreamyMemories/splack/releases/download/v0.0.1/Splack-0.0.1-macos-arm64.zip.sha256)
2. Open Splack. This preview is **ad-hoc signed and unnotarized**. If macOS can’t verify the developer, check the download. If you trust it, go to **System Settings → Privacy & Security → Open Anyway**. [Apple’s first-open instructions](https://support.apple.com/en-us/102445#openanyway)
3. Choose **Try the local demo** or connect an account. You can add the other service later in **Settings → Accounts** (`⌘,`).

For **Slack**, ask a teammate for the workspace’s public Client ID or [create a Slack app](docs/SLACK.md#setup). For **Google Chat**, ask your Workspace admin to share the [Desktop OAuth JSON](docs/GOOGLE.md#setup) privately. Sign in with your own account in your browser. Tokens stay in your Mac’s Keychain.

Splack reopens your last conversation and loads the other account when you select it. Drafts stay with their conversation while Splack is running and disappear when you quit. If a new build needs Keychain approval, use **Settings → Accounts → Reconnect → Review Keychain access**.

## Getting around

- **⌘K** finds conversations by name or a few words from a loaded message. Start with `@` for direct messages and group chats or `#` for channels and spaces. **⌘F** carries your query into message search.
- Drag conversations within a section, click the heading to collapse it, or right-click a conversation to pin or hide it. To bring one back, expand **Hidden**, right-click it and choose **Show in sidebar**.
- **Settings → Appearance** lets you choose an installed message font, adjust the size from 12 to 20 pt and pick a [theme](docs/THEMES.md).
- Turn on **Settings → Keyboard shortcuts → Vim navigation** for `Esc` to navigate, `h`/`l` to move between panes, `j`/`k` to select, `i` to type and `r` to reply.

## How much RAM?

![Splack used 75 MiB of memory at rest and 7.3 MiB on disk. Slack used 587 MiB and 273 MiB respectively.](docs/media/macos.svg)

Both apps were connected to the same Slack workspace for this snapshot. [Measurements, limitations and benchmarks](docs/PERFORMANCE.md)

## Preview limits

Slack sign-in, reading and a direct message were tested live. Google Chat sign-in, reading and local drafts were tested live; Google writes, Slack thread replies and file transfers still need live verification. Splack refreshes the active conversation about every 20 seconds. Slack unread badges and desktop notifications aren’t available yet. Huddles open in Slack or your browser.

## Build from source

Install [Xcode Command Line Tools](https://developer.apple.com/xcode/resources/) and [Blood](https://github.com/anomalyco/blood#get-started), then run:

```sh
git clone https://github.com/DreamyMemories/splack.git
cd splack
sh build.sh
open Splack.app
```

Run `blood test` for quick checks and `sh scripts/test-helpers.sh` for the offline Slack and Google fixtures. We run [GitHub Actions](https://github.com/DreamyMemories/splack/actions/workflows/macos.yml) manually when preparing a release. See [AGENTS.md](AGENTS.md) for packaging instructions.

## Credits

Shoutout to these works shaped Splack:

- [Anomaly](https://github.com/anomalyco) for [Blood](https://github.com/anomalyco/blood) and its native UI toolkit, [OpenCode](https://github.com/anomalyco/opencode) for the [themes](docs/THEMES.md), and [Hex](https://github.com/anomalyco/hex) for showing how welcoming a first run can be.
- The [Blood Slack](https://github.com/root-daemon/blood-slack) and [rust-slack](https://github.com/Nash0x7E2/rust-slack) projects for exploring just how small a native Slack client can be.
- [Rex](https://superlogical.com/rex) for the way the toolbar sits alongside the Mac window controls, [Linear](https://linear.app) for the quiet typography, [Discord](https://discord.com) for the workspace rail and [Google Chat](https://workspace.google.com/products/chat/) for keeping threads close to their conversations.
- [Catppuccin](https://catppuccin.com) for Mocha, our default palette, and [Cal Henderson](https://github.com/iamcal/emoji-data) for the emoji names and aliases. :raised_hands:

Splack is an independent project for me to play around with Blood which is pretty sick icl. [Third-party notices](notices/README.md)
