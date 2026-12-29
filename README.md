# Splack

Slack and Google Chat in one native Mac app. Because I'm so sick of the extra features and ram that slack eats.

https://github.com/user-attachments/assets/5b4b7e44-460b-469a-a4b9-6eb2d0415ece


Was a fun experiment to try out [Blood](https://github.com/anomalyco/blood). It draws the window, lays out the messages and handles the keyboard. Full native ;) 

Jump between conversations with **⌘K**, follow a thread or send a reaction. **⌘.** hides both sidebars when you’d like a bit of peace.

**Early preview · Apple silicon.** Slack messaging works. Google Chat sign-in and reading are verified; sending still needs a live test. The video uses fictional conversations.

## Try it

On an Apple silicon Mac running macOS 15 or later, open **Settings → Accounts** to try the local demo or connect a service.

Already using Splack at work? In the same Slack workspace, ask a teammate for the public [Slack Client ID](docs/SLACK.md#setup). For Google Chat, ask your Workspace admin to share the [Desktop OAuth JSON](docs/GOOGLE.md#setup) privately. Sign in with your own account. Tokens stay in your Mac’s Keychain.

For Vim keys, turn on **Settings → Keyboard shortcuts → Vim navigation**. Press `Esc` to navigate, `h`/`l` to move between panes, `j`/`k` to select, `i` to type and `r` to reply in a thread.

## How much RAM?

![Splack used 80 MiB of memory at rest and 6.8 MiB on disk. Slack used 597 MiB and 273 MiB respectively.](docs/media/macos.svg)

Both apps were connected to the same Slack workspace for this snapshot. [Measurements, limitations and benchmarks](docs/PERFORMANCE.md)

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
