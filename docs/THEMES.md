# Themes

`src/generated/themes.blood` holds OpenCode's built-in TUI themes, generated from
[anomalyco/opencode](https://github.com/anomalyco/opencode) at commit
`32db84ebf43ebc1ff76cfed6befc461e0f50f9cd`. OpenCode is MIT licensed; its notice is in
[`LICENSE.opencode`](../notices/LICENSE.opencode). Thanks to the original palette designers,
including [Catppuccin](https://catppuccin.com), [Dracula](https://draculatheme.com),
[Nord](https://www.nordtheme.com) and [Solarized](https://ethanschoonover.com/solarized/).
See [third-party notices](../notices/README.md).

It covers all 34 entries in OpenCode's list, except the `system` theme, which OpenCode
builds from the terminal's colors at run time. That makes 63 palettes: 29 themes with dark
and light modes, and five with one mode (Aura, Ayu, Catppuccin Frappe, Catppuccin
Macchiato, Night Owl), because OpenCode defines the same page color for both.

## Mapping

| Palette | Themes in `assets/` | `opencode`, `opencode-classic` in `assets/v2/` |
|---|---|---|
| `bg` | `background` | `background.base` |
| `sidebar` | `backgroundPanel` | `background.raised.base` |
| `panel` | `backgroundElement` | `background.raised.high` |
| `text` | `text` | `text.base` |
| `muted` | `textMuted` | `text.muted` |
| `accent` | `primary` | `hue.interactive.400` |
| `border` | `border` | `border.base` |
| `green` | `success` | `text.feedback.success.base` |

Some values differ from the source:

- The four Catppuccin flavours use [Mauve](https://catppuccin.com/palette/) (`secondary`) for
  buttons, links, carets and selection tints. Mocha uses `#cba6f7`, Macchiato `#c6a0f6`,
  Frappé `#ca9ee6` and Latte `#8839ef`.
- Catppuccin’s Peach (`markdownStrong`) highlights mentions, code and counts. On Latte,
  Peach is darkened to keep small text at 4.5:1 contrast against the light panels.
- Sender names use eight colours from each Catppuccin palette: Peach, Sky, Pink, Teal,
  Yellow, Mauve, Green and Lavender. A user ID selects the same colour in conversations
  and threads. When an ID is missing, Splack uses the display name. Latte uses darker
  versions of the colours that fall below 4.5:1 against the page.
- `selected` is computed: the strongest accent tint, up to 28%, on which `text` keeps 4.5:1
  contrast. Solarized Light gets white, the best its text color allows (4.45:1).
- Translucent colors are flattened onto `bg`.
- Lucent Orng has a transparent page. It uses Orng's `bg`, and its own `backgroundMenu`
  for `sidebar` and `panel`.

Other colors are unchanged, so `text` is below 4.5:1 on some surfaces in Solarized Dark,
Solarized Light and Tokyo Night Light. `green` is the success color, which is blue in the
Orng themes.

## Readable text in Settings

Settings and onboarding use six computed colors, so small text has 4.5:1 contrast in every
theme. The imported colors above never change. Each computed color equals the original
where that is already readable; otherwise it moves just far enough towards black or white.

| Color | From | Readable on |
|---|---|---|
| `label` | `text` | page, card, buttons and the selected row |
| `soft` | `muted` | page and card, also hovered |
| `link` | `accent` | page, card and the tinted Connect button |
| `ok` | `green` | page and card, also hovered |
| `on_accent` | `bg`, then `text`, then black or white | primary buttons |
| `accent_hover` | `accent` | hovered primary buttons, under `on_accent` |

`readable()` in `src/main.blood` puts `label`, `soft` and `ok` in place of `text`, `muted`
and `green` for everything inside Settings.

## Regenerate

With an OpenCode checkout at that commit:

```sh
python3 -I scripts/gen_themes.py path/to/opencode/packages/tui/src/theme/assets > src/generated/themes.blood
```

To recompute only the readable colors, no checkout is needed:

```sh
python3 -I scripts/gen_themes.py --derive src/generated/themes.blood > themes.new
mv themes.new src/generated/themes.blood
```
