# Splack

Slack and Google Chat in one native Mac app. Because I'm so sick of the extra features and ram that slack eats.

https://github.com/user-attachments/assets/5b4b7e44-460b-469a-a4b9-6eb2d0415ece


Was a fun experiment to try out [Blood](https://github.com/anomalyco/blood). It draws the window, lays out the messages and handles the keyboard. Full native ;) 

Jump between conversations with **⌘K**, follow a thread or send a reaction. **⌘.** hides both sidebars when you’d like a bit of peace.

**Early preview · Apple silicon.** Slack messaging is working. Google Chat is still being tested. The preview uses fictional conversations.

## Try it

On an Apple silicon Mac running macOS 15 or later, open **Settings → Accounts** to [connect Slack](docs/SLACK.md#setup), [set up Google Chat](docs/GOOGLE.md#setup) or try the local demo.

## Build from source

Install [Xcode Command Line Tools](https://developer.apple.com/xcode/resources/) and [Blood](https://github.com/anomalyco/blood#get-started), then run:

```sh
git clone https://github.com/DreamyMemories/splack.git
cd splack
sh build.sh
open Splack.app
```

See [AGENTS.md](AGENTS.md) for development and tests. Each push to `main` produces a [test build](https://github.com/DreamyMemories/splack/actions/workflows/macos.yml) you can download for 14 days with a GitHub account.

## Credits

Shoutout to these works shaped Splack:

- [Anomaly](https://github.com/anomalyco) for [Blood](https://github.com/anomalyco/blood) and its native UI toolkit, [OpenCode](https://github.com/anomalyco/opencode) for the [themes](docs/THEMES.md), and [Hex](https://github.com/anomalyco/hex) for showing how welcoming a first run can be.
- The [Blood Slack](https://github.com/root-daemon/blood-slack) and [rust-slack](https://github.com/Nash0x7E2/rust-slack) projects for exploring just how small a native Slack client can be.
- [Rex](https://superlogical.com/rex) for the way the toolbar sits alongside the Mac window controls, [Linear](https://linear.app) for the quiet typography, [Discord](https://discord.com) for the workspace rail and [Google Chat](https://workspace.google.com/products/chat/) for keeping threads close to their conversations.
- [Catppuccin](https://catppuccin.com) for Mocha, our default palette, and [Cal Henderson](https://github.com/iamcal/emoji-data) for the emoji names and aliases. :raised_hands:

Splack is an independent project for me to play around with Blood which is pretty sick icl. [Third-party notices](notices/README.md)
