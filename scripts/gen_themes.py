#!/usr/bin/env python3
"""Generate themes.blood from OpenCode's built-in TUI themes.

usage: python3 -I scripts/gen_themes.py ASSETS_DIR > src/generated/themes.blood

ASSETS_DIR is packages/tui/src/theme/assets from an anomalyco/opencode checkout
at COMMIT. See docs/THEMES.md for the token mapping.
"""
import json
import pathlib
import re
import sys

COMMIT = "32db84ebf43ebc1ff76cfed6befc461e0f50f9cd"
# OpenCode's list, minus the runtime-generated "system" theme.
V1 = """aura ayu carbonfox catppuccin catppuccin-frappe catppuccin-macchiato cobalt2
cursor dracula everforest flexoki github gruvbox kanagawa lucent-orng material matrix
mercury monokai nightowl nord one-dark orng osaka-jade palenight rosepine solarized
synthwave84 tokyonight vercel vesper zenburn""".split()
V2 = ["opencode", "opencode-classic"]
FIRST = ["Catppuccin Mocha", "Catppuccin Macchiato", "Catppuccin Frappe", "Catppuccin Latte",
         "OpenCode Dark", "OpenCode Light", "OpenCode Classic Dark", "OpenCode Classic Light"]
NAMES = {"opencode": "OpenCode", "opencode-classic": "OpenCode Classic", "github": "GitHub", "one-dark": "One",
         "nightowl": "Night Owl", "rosepine": "Rose Pine", "synthwave84": "Synthwave '84",
         "tokyonight": "Tokyo Night", "catppuccin-frappe": "Catppuccin Frappe"}
FIELDS = ["bg", "sidebar", "panel", "text", "muted", "accent", "border", "green", "selected"]


def rgba(value):
    if value in ("transparent", "none"):
        return (0, 0, 0, 0.0)
    digits = value[1:]
    if not re.fullmatch(r"[0-9a-fA-F]{3,4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8}", digits):
        raise ValueError(f"bad color {value!r}")
    if len(digits) < 6:
        digits = "".join(c * 2 for c in digits)
    parts = [int(digits[i:i + 2], 16) for i in range(0, len(digits), 2)]
    return (*parts[:3], parts[3] / 255 if len(parts) == 4 else 1.0)


def mix(under, over, amount):
    return tuple(round(u + (o - u) * amount) for u, o in zip(under, over))


def luminance(color):
    r, g, b = (c / 255 / 12.92 if c / 255 <= 0.04045 else ((c / 255 + 0.055) / 1.055) ** 2.4 for c in color)
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def contrast(a, b):
    low, high = sorted((luminance(a), luminance(b)))
    return (high + 0.05) / (low + 0.05)


def v1(source, mode, fallback=None, *, accent="primary"):
    defs, theme = source.get("defs", {}), source["theme"]

    def color(value, depth=0):
        if depth > 20:
            raise ValueError("circular color reference")
        if isinstance(value, dict):
            return color(value[mode], depth + 1)
        if value.startswith("#") or value in ("transparent", "none"):
            return rgba(value)
        return color(defs[value] if value in defs else theme[value], depth + 1)

    raw = {field: color(theme[key]) for field, key in {
        "bg": "background", "sidebar": "backgroundPanel", "panel": "backgroundElement",
        "text": "text", "muted": "textMuted", "accent": accent, "border": "border",
        "green": "success"}.items()}
    if raw["bg"][3] == 0:
        # A window has no terminal behind it: borrow a page, then use the theme's own menu tint.
        raw["bg"] = fallback
        raw["sidebar"] = raw["panel"] = color(theme["backgroundMenu"])
    return raw


def merge(base, over):
    if not (isinstance(base, dict) and isinstance(over, dict)):
        return over
    return {**base, **{k: merge(base.get(k), v) for k, v in over.items()}}


def v2(source, mode):
    root = merge(source["base"], source[mode])

    def color(path, depth=0):
        if depth > 20:
            raise ValueError("circular color reference")
        value = root
        for i, key in enumerate(path.split(".")):
            if isinstance(value, str) and value.startswith("$"):  # hue alias
                return color(".".join([value[1:], *path.split(".")[i:]]), depth + 1)
            value = value[key]
        return color(value[1:], depth + 1) if value.startswith("$") else rgba(value)

    return {field: color(path) for field, path in {
        "bg": "background.base", "sidebar": "background.raised.base", "panel": "background.raised.high",
        "text": "text.base", "muted": "text.muted", "accent": "hue.interactive.400",
        "border": "border.base", "green": "text.feedback.success.base"}.items()}


def selected(p):
    """Strongest accent tint of the sidebar on which text keeps 4.5:1, or the nearest to it."""
    away = (0, 0, 0) if luminance(p["text"]) > luminance(p["bg"]) else (255, 255, 255)
    for base in (p["sidebar"], p["bg"]):
        for percent in range(28, 11, -1):
            tint = mix(base, p["accent"], percent / 100)
            if contrast(p["text"], tint) >= 4.5:
                return tint
    # Low-contrast themes: tint first, then move away from the text color.
    tint = mix(p["bg"], p["accent"], 0.18)
    for percent in range(1, 101):
        color = mix(tint, away, percent / 100)
        if contrast(p["text"], color) >= 4.5:
            return color
    return away  # Solarized Light: even white gives its text only 4.45:1.


def flatten(raw):
    bg = raw["bg"][:3]
    if raw["bg"][3] != 1:
        raise ValueError("page must be opaque")
    p = {field: mix(bg, c[:3], c[3]) for field, c in raw.items()}
    p["selected"] = selected(p)
    return p


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    root = pathlib.Path(sys.argv[1])
    load = lambda name: json.loads((root / f"{name}.json").read_text())
    out = {}
    orng = load("orng")
    for name in V1 + V2:
        source = load(f"v2/{name}" if name in V2 else name)
        if name in V2:
            modes = {m: v2(source, m) for m in ("dark", "light")}
        else:
            # Catppuccin's Mauve is the secondary colour in OpenCode's palettes.
            accent = "secondary" if name.startswith("catppuccin") else "primary"
            modes = {m: v1(source, m, v1(orng, m)["bg"] if name == "lucent-orng" else None,
                           accent=accent) for m in ("dark", "light")}
        title = NAMES.get(name, name.replace("-", " ").title())
        dark = {m: luminance(p["text"][:3]) > luminance(p["bg"][:3]) for m, p in modes.items()}
        if modes["dark"]["bg"] == modes["light"]["bg"] and dark["dark"] == dark["light"]:
            # OpenCode also offers these in one mode only.
            out[title] = flatten(modes["dark" if dark["dark"] else "light"])
        else:
            for mode, raw in modes.items():
                label = {"dark": "Catppuccin Mocha", "light": "Catppuccin Latte"}[mode] if name == "catppuccin" else f"{title} {mode.title()}"
                out[label] = flatten(raw)
    order = FIRST + sorted((n for n in out if n not in FIRST), key=str.lower)
    print("namespace splack\n")
    print("// Generated by scripts/gen_themes.py. Do not edit; see docs/THEMES.md for sources and licenses.")
    print(f"// Source: anomalyco/opencode@{COMMIT}\n")
    print("priv struct Palette {\n    name: str")
    print("\n".join(f"    {field}: u32" for field in FIELDS))
    print("}\n")
    print(f"priv const THEME_COUNT: u64 = {len(order)}\n")
    print("/// The theme at `i`; out-of-range indexes give Catppuccin Mocha.")
    print("priv fn palette(i: u64) -> Palette {\n    match i {")
    for i, name in enumerate(order[1:] + order[:1], 1):
        colors = ", ".join("%s: 0x%02x%02x%02x" % (f, *out[name][f]) for f in FIELDS)
        print(f'        {i if i < len(order) else "_"} => Palette {{ name: "{name}", {colors} }}')
    print("    }\n}")
    for name in order:
        p = out[name]
        low = [f"{f} {contrast(p['text'], p[f]):.1f}" for f in ("bg", "sidebar", "panel") if contrast(p["text"], p[f]) < 4.5]
        note = f"  text below 4.5 on: {', '.join(low)}" if low else ""
        print(f"{name}: selected {contrast(p['text'], p['selected']):.2f}{note}", file=sys.stderr)


if __name__ == "__main__":
    main()
