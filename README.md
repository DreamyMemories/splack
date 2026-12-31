<h1 align="center">
  <img src="resources/Mark.png" width="112" height="112" alt=""><br>
  Splack
</h1>

Slack and Google Chat in one native Mac app. Because I'm so sick of the extra features and ram that slack eats and the separation of 2 apps for work.

https://github.com/user-attachments/assets/f96112a9-e56b-4358-948e-a68e69c8d95f

Was a fun experiment to try out [Blood](https://github.com/anomalyco/blood). Full native ;). Completely slopped up with only features in my mind to be built.

The 40-second tour shows **Splack 0.1.0** in [Blood Red](docs/THEMES.md#blood-red) with fictional conversations. [Watch the MP4](https://raw.githubusercontent.com/DreamyMemories/splack/main/docs/media/splack.mp4) · [View a screenshot](docs/media/splack.png)

**[Download Splack 0.2.1 (DMG)](https://github.com/DreamyMemories/splack/releases/download/v0.2.1/Splack-0.2.1-macos-arm64.dmg)** · [ZIP](https://github.com/DreamyMemories/splack/releases/download/v0.2.1/Splack-0.2.1-macos-arm64.zip) · [Release notes](https://github.com/DreamyMemories/splack/releases/tag/v0.2.1)

Early preview for **Apple silicon · macOS 15 or later**. [DMG checksum](https://github.com/DreamyMemories/splack/releases/download/v0.2.1/Splack-0.2.1-macos-arm64.dmg.sha256) · [ZIP checksum](https://github.com/DreamyMemories/splack/releases/download/v0.2.1/Splack-0.2.1-macos-arm64.zip.sha256) · [Build from source](#build-from-source)

## Try it

1. Open the DMG or unzip the ZIP, then drag **Splack** to **Applications**.
2. Open Splack. This preview is ad-hoc signed and unnotarized. If macOS blocks it, verify the download and follow [Apple’s first-open instructions](https://support.apple.com/en-us/102445#openanyway).
3. Choose **Try the local demo** or sign in with your team’s [Slack Client ID](docs/SLACK.md#setup) or [Google Chat OAuth JSON](docs/GOOGLE.md#setup).

Tokens stay in Keychain. Signing out clears that account’s saved drafts and history. [Storage and recovery](docs/STORAGE.md) · [Feature coverage and limits](docs/PARITY.md)

## Getting around

These are the defaults in 0.2.1. Change them in **Settings → Keyboard shortcuts**. Choose **Preview keys** there or **Customize Splack** on the welcome screen to see arrow editing and Vim in action.

| Shortcut | Action |
| --- | --- |
| **⌘K** | Open the palette. Use `@` for people and groups, `#` for channels and spaces, or `>` for actions. |
| **Tab** · **⇧Tab** | Complete a suggestion or move to the next section · Previous section |
| **⌘F** · **⌘S** | Find messages · Save or remove a search in the palette |
| **⇧⌘A** · **⌘J** | Open Inbox · Jump to the first unread message |
| **⌥↑** | In an empty draft, select the newest message or reply. Move with ↑ and ↓. Esc returns to the draft. |
| **E** · **D** · **R** · **T** | With a message selected: edit yours · Ask to delete yours · React · Reply in thread |
| **⌘U** · **⌘V** | Attach files · Paste text, files or a screenshot |
| **⇧Return** · **⇧⌘E** | Add a line or continue a list · Preview the draft |
| **⌘B** · **⌘I** · **⇧⌘C** | Bold · Italic · Inline code |
| **⇧⌘P** · **⇧⌘H** | Pin or unpin · Hide or restore a conversation |
| **⌥↑** · **⌥↓** | Move a conversation within its section |
| **⌘/** · **⌘.** | Toggle the workspace rail · Toggle focus mode |
| **⌘T** · **⌥⌘T** | Open a new tab. Type a conversation name or press Tab for threads · Open the current thread in a tab |
| **⌘1–6** · **⌃Tab** | Go to a tab by number · Next tab |
| **⌘D** · **⌘\\** | Split right · Split down |
| **⌘[** · **⌘]** · **⌥⌘ arrows** | Previous pane · Next pane · Focus a pane by direction |
| **⌘E** · **⌘W** | Maximize or restore a pane · Close the focused pane and keep Splack open |
| **⌘+** · **⌘−** · **⌘0** | Zoom the whole app in, out or back to 100%. **⌘=** also zooms in. |
| **⌘R** · **⌘,** | Refresh · Open Settings |

Drag a pane by its title to move it, or drag a divider to resize it. Right-click a conversation to open it in a new tab or split. Drag conversations to reorder them or click a section heading to collapse it.

With **Edit with arrow keys** on, press `↑` in an empty draft to edit your last message. Use `↑` and `↓` to browse your messages, `Return` to save or `Esc` to go back. `Esc` keeps unfinished changes until you quit or sign out.

In Vim mode, press `Esc` to navigate, `h` / `l` to move between the sidebar, messages and thread, `j` / `k` to go down or up, `g` / `G` to jump to the first or last loaded message, `i` to type, `a` to react, `r` to reply, `t` for My threads and `/` to search.

## How much RAM?

![Splack used 81 MiB of memory at rest and 7.9 MiB on disk. Slack used 621 MiB and 273 MiB respectively.](docs/media/macos.svg)

Splack 0.0.2 and Slack for Mac, connected to the same workspace on an Apple M4 Mac with the screen locked. [Benchmarks and methodology](docs/PERFORMANCE.md)

## Build from source

Install [Xcode Command Line Tools](https://developer.apple.com/xcode/resources/) and [Blood](https://github.com/anomalyco/blood#get-started), then run:

```sh
git clone https://github.com/DreamyMemories/splack.git
cd splack
sh build.sh
open Splack.app
```

## Credits

Shoutout to these works shaped Splack:

- [Anomaly](https://github.com/anomalyco) for [Blood](https://github.com/anomalyco/blood) and its native UI toolkit, [OpenCode](https://github.com/anomalyco/opencode) for the [themes](docs/THEMES.md), and [Hex](https://github.com/anomalyco/hex) for showing how welcoming a first run can be.
- The [Blood Slack](https://github.com/root-daemon/blood-slack) and [rust-slack](https://github.com/Nash0x7E2/rust-slack) projects for exploring just how small a native Slack client can be.
- [Rex](https://superlogical.com/rex) for the way the toolbar sits alongside the Mac window controls, [Linear](https://linear.app) for the quiet typography, [Discord](https://discord.com) for the workspace rail and [Google Chat](https://workspace.google.com/products/chat/) for keeping threads close to their conversations.
- [Catppuccin](https://catppuccin.com) for Mocha, our default palette, and [Cal Henderson](https://github.com/iamcal/emoji-data) for the emoji names and aliases. :raised_hands:

Splack is an independent project for me to play around with Blood which is pretty sick icl. [Third-party notices](notices/README.md)
