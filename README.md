<h1 align="center">
  <img src="resources/Mark.png" width="112" height="112" alt=""><br>
  Splack
</h1>

Slack and Google Chat in one native Mac app. Because I'm so sick of the extra features and ram that slack eats.

https://github.com/user-attachments/assets/f96112a9-e56b-4358-948e-a68e69c8d95f

Was a fun experiment to try out [Blood](https://github.com/anomalyco/blood). It draws the window, lays out the messages and handles the keyboard. Full native ;)

The 40-second tour shows **Splack 0.1.0** in [Blood Red](docs/THEMES.md#blood-red) with fictional conversations. [Watch the MP4](https://raw.githubusercontent.com/DreamyMemories/splack/main/docs/media/splack.mp4) · [View a screenshot](docs/media/splack.png)

**[Download Splack 0.1.0 (DMG)](https://github.com/DreamyMemories/splack/releases/download/v0.1.0/Splack-0.1.0-macos-arm64.dmg)** · [ZIP](https://github.com/DreamyMemories/splack/releases/download/v0.1.0/Splack-0.1.0-macos-arm64.zip) · [Release notes](https://github.com/DreamyMemories/splack/releases/tag/v0.1.0)

Early preview for **Apple silicon · macOS 15 or later**. [DMG checksum](https://github.com/DreamyMemories/splack/releases/download/v0.1.0/Splack-0.1.0-macos-arm64.dmg.sha256) · [ZIP checksum](https://github.com/DreamyMemories/splack/releases/download/v0.1.0/Splack-0.1.0-macos-arm64.zip.sha256) · [Build from source](#build-from-source)

## Try it

1. Open the disk image, drag **Splack** to **Applications** and eject the disk image. If you chose the ZIP, unzip it first.
2. Open Splack. This preview is **ad-hoc signed and unnotarized**. If macOS can’t verify the developer, check the download. If you trust it, go to **System Settings → Privacy & Security → Open Anyway**. [Apple’s first-open instructions](https://support.apple.com/en-us/102445#openanyway)
3. Choose **Try the local demo** or connect an account. You can add the other service later in **Settings → Accounts** (`⌘,`).

For **Slack**, ask a teammate for the workspace’s public Client ID or [create a Slack app](docs/SLACK.md#setup). For **Google Chat**, ask your Workspace admin to share the [Desktop OAuth JSON](docs/GOOGLE.md#setup) privately. Sign in with your own account in your browser. Tokens stay in your Mac’s Keychain.

## What’s new in 0.1.0

- **One command palette.** Press **⌘K** to find a conversation, jump to a loaded message or run an action. Try `>follow` in a thread or `>shortcuts` to see the keyboard controls.
- **Faster switching.** Hover over a conversation, move to it with the keyboard or highlight it in ⌘K. Splack starts fetching its first page while you decide. A click reuses that request. Cached conversations open immediately and refresh in place.
- **Pick up where you left off.** Splack remembers room and thread drafts, recent messages, followed threads and reading positions. It checks your account and conversation access before restoring anything, so reopening still needs a connection.
- **Multiline drafts.** Paste Markdown, including numbered lists, code blocks and tables. Choose **Aa** to format a selection or **⇧⌘E** to preview it. Splack sends [suitable tables](docs/PARITY.md#writing-messages) as aligned code blocks so people reading in other clients can see the columns.
- **Emoji as you type.** Try `:la`, use the arrow keys and press Return or Tab to insert a match. The same keys pick a person after `@`. Accepting a suggestion leaves the message in your draft.
- **Resizable panels.** Drag either divider or double-click to reset it. The thread pane keeps the reply you’re reading in view. Use the bookmark to find a thread later in **My threads → Following**.
- **Actions beside the message.** Hover for rounded controls and shortcut hints. Click **…** or right-click to copy, edit or delete your own messages. Reactions, profiles, edits and delete confirmations open beside the conversation. You can attach a file directly to a thread.
- **Slack details.** Active and away indicators, workspace emoji, inline image previews and edited labels. Small previews sharpen in place as you scroll.
- **Split conversations.** Press **⌘D** or **⇧⌘D** to put up to six conversations side by side, from Slack and Google Chat together. Each pane keeps its own place, thread and draft, and the arrangement comes back the next time you open Splack. Try it with `open -n Splack.app --args --demo --panes`.
- **64 themes.** Catppuccin Mocha is still the default. Choose **Blood Red** in **Settings → Appearance**, pick an installed font and adjust message size from 12 to 20 pt.

## Getting around

| Shortcut | Action |
| --- | --- |
| **⌘K** | Open the palette. Start with `@` for people and groups, `#` for channels and spaces, or `>` for actions. |
| **Tab** · **⇧Tab** | Cycle through All, Conversations, Messages and Actions in the palette. |
| **⌘⇧A** | Open Inbox: direct messages, mentions and thread replies from your connected accounts. |
| **⌘J** | Jump to the first unread message in the conversation. |
| **⌘F** | Find messages, including the query you started in ⌘K. |
| **⇧Return** · **⇧⌘E** | Add a line or continue a list · Preview the draft. |
| **⌘B** · **⌘I** · **⇧⌘C** | Bold · Italic · Inline code. |
| **⌘⇧P** · **⌘⇧H** | Pin or unpin · Hide or restore a conversation. |
| **⌥↑** · **⌥↓** | Move the focused conversation within its section. |
| **⌘/** · **⌘.** | Toggle the workspace rail · Hide both sidebars for focus mode. |
| **⌘D** · **⇧⌘D** | Split right · Split down. |
| **⌘[** · **⌘]** · **⌃⌘ arrows** | Previous pane · Next pane · Focus the pane in that direction. |
| **⇧⌘.** · **⇧⌘W** | Zoom the pane or show all panes · Close the pane. |
| **⌘R** · **⌘,** | Refresh · Open Settings. |

Drag a pane by its title to move it, or drag the space between panes to resize them. Right-click a conversation in the sidebar to open it in a new pane.

Drag conversations to reorder them or click a section heading to collapse it. To restore a hidden conversation, expand **Hidden**, right-click the row and choose **Show in sidebar**.

Open **Settings → Keyboard shortcuts** and click a shortcut to change it. Splack warns you when the keys are already in use and keeps typing, editing and macOS keys out of reach. You can remove a shortcut, reset it or reset them all.

Turn on **Vim navigation** on the same page. Its keys can be changed too. By default, press `Esc` to navigate, `h` / `l` to change panes, `j` / `k` to move, `g` / `G` to jump to the first or last loaded message, `i` to type, `r` to reply, `t` for My threads and `/` to search.

## How much RAM?

![Splack used 81 MiB of memory at rest and 7.9 MiB on disk. Slack used 621 MiB and 273 MiB respectively.](docs/media/macos.svg)

The chart and video use a locked-screen comparison of the 0.0.2 development build and Slack for Mac on the same Apple M4 Mac and workspace. In a separate test with **0.1.0 hidden**, Splack used **65 MiB** and its main process averaged **0.15% of one core** over a minute. [Measurements, limitations and navigation benchmarks](docs/PERFORMANCE.md)

## What stays on your Mac

Splack encrypts drafts and recent history with Apple CryptoKit (AES-256-GCM). Each provider’s key lives in its Keychain session. Signing out removes that key and the saved conversations. If a rebuild needs approval, sync pauses until you choose **Settings → Accounts → Reconnect → Review Keychain access**.

Preferences, conversation IDs and caches of names, avatars and emoji are stored separately. Private Slack image previews stay in memory. [Storage details and recovery](docs/STORAGE.md)

## Updates

Builds with a release key can check GitHub once a day and download a signed update. Splack installs it only when you choose **Settings → Updates → Install & Restart**. You can turn off automatic downloads there. **0.1.0 has no updater**, so replace that version by hand. [How updates are checked and installed](docs/UPDATES.md)

## Preview limits

We tested sign-in, channels or spaces, DMs, groups, threads and local drafts on both services. We also sent a Slack DM. Google writes, Slack thread replies, edits, reactions and full file transfers have offline tests only. Splack refreshes the active conversation about every 20 seconds. Slack unread badges and desktop notifications aren’t available yet. Huddles open in Slack or your browser. [Feature coverage and limits](docs/PARITY.md)

## Build from source

Install [Xcode Command Line Tools](https://developer.apple.com/xcode/resources/) and [Blood](https://github.com/anomalyco/blood#get-started), then run:

```sh
git clone https://github.com/DreamyMemories/splack.git
cd splack
sh build.sh
open Splack.app
```

To try the tour’s colors without signing in, run `open -n Splack.app --args --demo --blood-red --expanded --thread`.

Run `blood test` for quick checks and `sh scripts/test-helpers.sh` for the offline Slack, Google and link preview fixtures. We run [GitHub Actions](https://github.com/DreamyMemories/splack/actions/workflows/macos.yml) manually when preparing a release. See [AGENTS.md](AGENTS.md) for packaging instructions.

## Credits

Shoutout to these works shaped Splack:

- [Anomaly](https://github.com/anomalyco) for [Blood](https://github.com/anomalyco/blood) and its native UI toolkit, [OpenCode](https://github.com/anomalyco/opencode) for the [themes](docs/THEMES.md), and [Hex](https://github.com/anomalyco/hex) for showing how welcoming a first run can be.
- The [Blood Slack](https://github.com/root-daemon/blood-slack) and [rust-slack](https://github.com/Nash0x7E2/rust-slack) projects for exploring just how small a native Slack client can be.
- [Rex](https://superlogical.com/rex) for the way the toolbar sits alongside the Mac window controls, [Linear](https://linear.app) for the quiet typography, [Discord](https://discord.com) for the workspace rail and [Google Chat](https://workspace.google.com/products/chat/) for keeping threads close to their conversations.
- [Catppuccin](https://catppuccin.com) for Mocha, our default palette, and [Cal Henderson](https://github.com/iamcal/emoji-data) for the emoji names and aliases. :raised_hands:

Splack is an independent project for me to play around with Blood which is pretty sick icl. [Third-party notices](notices/README.md)
