# Splack

Slack and Google Chat in one native Mac app. Because replying “cheers” shouldn’t require a RAM upgrade.

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="media/splack.png">
  <img alt="Splack demo: jumping to a chat, reading a thread, picking emoji and switching themes" src="media/intro.webp" width="960">
</picture>

[Watch the 16-second intro in 1080p](https://raw.githubusercontent.com/DreamyMemories/splack/main/media/splack.mp4) · [View a still screenshot](media/splack.png)

[Blood](https://github.com/anomalyco/blood) draws the window, lays out the messages and handles the keyboard. It compiles to native code, so there’s no copy of Chromium coming along for the biscuits.

Jump between conversations with **⌘K**, follow a thread or send a reaction. **⌘.** hides both sidebars when you’d like a bit of peace.

**Early preview · Apple silicon.** Slack messaging is working. Google Chat is still being tested. The preview uses fictional conversations.

## Credits

Cheers to the people whose work shaped Splack:

- [Anomaly](https://github.com/anomalyco) for [Blood](https://github.com/anomalyco/blood) and its native UI toolkit, [OpenCode](https://github.com/anomalyco/opencode) for the [themes](THEMES.md), and [Hex](https://github.com/anomalyco/hex) for showing how welcoming a first run can be.
- The [Blood Slack](https://github.com/root-daemon/blood-slack) and [rust-slack](https://github.com/Nash0x7E2/rust-slack) projects for exploring just how small a native Slack client can be.
- [Rex](https://superlogical.com/rex) for the way the toolbar sits alongside the Mac window controls, [Linear](https://linear.app) for the quiet typography, [Discord](https://discord.com) for the workspace rail and [Google Chat](https://workspace.google.com/products/chat/) for keeping threads close to their conversations.
- [Catppuccin](https://catppuccin.com) for Mocha, our default palette, and [Cal Henderson](https://github.com/iamcal/emoji-data) for the emoji names and aliases. :raised_hands:

Splack is an independent project. [Third-party notices](notices/README.md)
