#!/usr/bin/env python3
"""Generate themes.blood from OpenCode's built-in TUI themes and Splack's own.

usage: python3 -I scripts/gen_themes.py ASSETS_DIR > src/generated/themes.blood
       python3 -I scripts/gen_themes.py --derive THEMES_BLOOD > NEW_THEMES_BLOOD

ASSETS_DIR is packages/tui/src/theme/assets from an anomalyco/opencode checkout
at COMMIT. See docs/THEMES.md for the token mapping. --derive keeps the colors of
an already generated file and only recomputes the DERIVED ones, without a checkout.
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
# Readable variants for Settings and onboarding; the imported colors above stay as they are.
DERIVED = ["label", "soft", "link", "ok", "on_accent", "accent_hover"]
AUTHORS = ["Peach", "Sky", "Pink", "Teal", "Yellow", "Mauve", "Green", "Lavender"]
# The two OpenCode theme formats use different names for the same syntax colors.
SYNTAX = {
    "plain": ("markdownCodeBlock", "markdown.codeBlock"),
    "comment": ("syntaxComment", "syntax.comment"),
    "keyword": ("syntaxKeyword", "syntax.keyword"),
    "function": ("syntaxFunction", "syntax.function"),
    "string": ("syntaxString", "syntax.string"),
    "number": ("syntaxNumber", "syntax.number"),
    "typename": ("syntaxType", "syntax.type"),
    "symbol": ("syntaxOperator", "syntax.operator"),
    "property": ("syntaxVariable", "syntax.variable"),
    "punctuation": ("syntaxPunctuation", "syntax.punctuation"),
    "added": ("diffAdded", "diff.text.added"),
    "removed": ("diffRemoved", "diff.text.removed"),
}
# Splack's own themes. Saved choices are list positions, so these stay last and new ones go at the end.
CUSTOM = {
    "Blood Red": {
        "bg": "#0f0b0c", "sidebar": "#191213", "panel": "#21181a", "text": "#f6eded", "muted": "#a99a9b",
        "accent": "#f43a40", "border": "#3b272a", "green": "#7fd9a2", "emphasis": "#ffb07c",
        "Peach": "#ff9d76", "Sky": "#72d2f1", "Pink": "#ff94bd", "Teal": "#62dcc5",
        "Yellow": "#ffd36b", "Mauve": "#cba6ff", "Green": "#a0e082", "Lavender": "#adbbff",
        "heading": "#ff696d", "inline_code": "#ffb07c", "plain": "#f6eded", "comment": "#a99a9b",
        "keyword": "#ff8891", "function": "#72d2f1", "string": "#a0e082", "number": "#ffb07c",
        "typename": "#ffd36b", "symbol": "#62dcc5", "property": "#cba6ff",
        "punctuation": "#e4d5d6", "added": "#7fd9a2", "removed": "#ff696d",
    },
}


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


def linear(c):
    return c / 255 / 12.92 if c / 255 <= 0.04045 else ((c / 255 + 0.055) / 1.055) ** 2.4


def blend(under, over, alpha):
    """The color the window shows for `over` at `alpha`."""
    out = (linear(u) + (linear(o) - linear(u)) * alpha for u, o in zip(under, over))
    return tuple(round(255 * (12.92 * c if c <= 0.0031308 else 1.055 * c ** (1 / 2.4) - 0.055)) for c in out)


def luminance(color):
    r, g, b = map(linear, color)
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def ratio(a, b):
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)


def contrast(a, b):
    return ratio(luminance(a), luminance(b))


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
        "green": "success", "heading": "markdownHeading", "inline_code": "markdownCode"}.items()}
    raw.update({field: color(theme[key]) for field, (key, _) in SYNTAX.items()})
    if accent == "secondary":
        raw["emphasis"] = color(theme["markdownStrong"])
        prefix = theme["secondary"][mode].removesuffix("Mauve")
        for tone in AUTHORS:
            raw[tone] = color(prefix + tone)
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

    raw = {field: color(path) for field, path in {
        "bg": "background.base", "sidebar": "background.raised.base", "panel": "background.raised.high",
        "text": "text.base", "muted": "text.muted", "accent": "hue.interactive.400",
        "border": "border.base", "green": "text.feedback.success.base",
        "heading": "markdown.heading", "inline_code": "markdown.code"}.items()}
    raw.update({field: color(path) for field, (_, path) in SYNTAX.items()})
    return raw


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


def readable(color, surfaces, end):
    """`color` itself if it has 4.5:1 on every surface luminance, or the smallest move towards `end` that has."""
    for percent in range(101):
        out = mix(color, end, percent / 100)
        if all(ratio(luminance(out), surface) >= 4.5 for surface in surfaces):
            return out
    raise ValueError(f"no readable variant of {color}")


def tint(under, over, alpha):
    """The luminance of a translucent layer, which Blood blends in linear light."""
    return under + (over - under) * alpha


def derive(p):
    black, white = (0, 0, 0), (255, 255, 255)
    end = white if luminance(p["text"]) > luminance(p["bg"]) else black
    # The hovered account row, and the accent pill on it. Alphas match src/settings/welcome.blood.
    light = {field: luminance(p[field]) for field in FIELDS}
    # Messages, threads and the composer preview can use different surfaces.
    for field in ("heading", "inline_code", *SYNTAX):
        p[field] = readable(p[field], [light["bg"], light["sidebar"], light["panel"]], end)
    row = tint(light["sidebar"], light["selected"], 0.30)
    pills = [tint(under, light["accent"], 0.08) for under in (light["sidebar"], row)]
    page = [light["bg"], light["sidebar"], row]
    p["label"] = readable(p["text"], [*page, light["panel"], light["selected"]], end)
    p["soft"] = readable(p["muted"], page, end)
    p["link"] = readable(p["accent"], [*page, *pills], end)
    p["ok"] = readable(p["green"], page, end)
    best = max((black, white), key=lambda c: contrast(c, p["accent"]))
    p["on_accent"] = next(c for c in (p["bg"], p["text"], best) if contrast(c, p["accent"]) >= 4.5)
    # Hover fades towards the page, unless that would swallow the label.
    fade = blend(p["bg"], p["accent"], 0.86)
    away = white if luminance(p["on_accent"]) < luminance(p["accent"]) else black
    p["accent_hover"] = fade if contrast(p["on_accent"], fade) >= 4.5 else mix(p["accent"], away, 0.14)


def generated(path):
    """The imported colors of a themes.blood file, in list order."""
    out = {}
    for name, colors in re.findall(r'Palette \{ name: "([^"]+)", (.*) \}', pathlib.Path(path).read_text()):
        found = dict(re.findall(r"(\w+): (0x[0-9a-f]{6})\b", colors))
        out[name] = {f: rgba("#" + found[f][2:])[:3] for f in (*FIELDS, "heading", "inline_code", *SYNTAX)}
        if emphasis := re.search(r"emphasis: \.Some\(0x([0-9a-f]{6})\)", colors):
            out[name]["emphasis"] = rgba("#" + emphasis[1])[:3]
            values = re.search(r"authors: \.Some\(\[([^\]]+)\]\)", colors)[1].split(", ")
            for tone, value in zip(AUTHORS, values, strict=True):
                out[name][tone] = rgba("#" + value[2:])[:3]
    if not out:
        raise ValueError(f"no palettes in {path}")
    return out


def flatten(raw):
    bg = raw["bg"][:3]
    if raw["bg"][3] != 1:
        raise ValueError("page must be opaque")
    p = {field: mix(bg, c[:3], c[3]) for field, c in raw.items()}
    p["selected"] = selected(p)
    if "emphasis" in p:
        # Darken bright pastels just enough for small text on Latte's light surfaces.
        surfaces = [luminance(p[f]) for f in ("bg", "sidebar", "panel")]
        p["emphasis"] = readable(p["emphasis"], surfaces, (0, 0, 0))
        for tone in AUTHORS:
            p[tone] = readable(p[tone], [luminance(bg)], (0, 0, 0))
    return p


def imported(root):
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
    return out


def write(out):
    out = {**out, **{name: flatten({f: rgba(c) for f, c in p.items()}) for name, p in CUSTOM.items()}}
    for p in out.values():
        derive(p)
    order = FIRST + sorted((n for n in out if n not in FIRST and n not in CUSTOM), key=str.lower) + list(CUSTOM)
    print("namespace splack\n")
    print("// Generated by scripts/gen_themes.py. Do not edit; see docs/THEMES.md for sources and licenses.")
    print(f"// Source: anomalyco/opencode@{COMMIT}, then Splack's own: {', '.join(CUSTOM)}.\n")
    print("@derive(Copy)\npriv struct SyntaxPalette {")
    print("\n".join(f"    {field}: u32" for field in SYNTAX))
    print("}\n")
    print("priv struct Palette {\n    name: str")
    print("\n".join(f"    {field}: u32" for field in FIELDS))
    print("    heading: u32\n    inline_code: u32\n    syntax: SyntaxPalette")
    print("    // Computed for 4.5:1 text in Settings and onboarding.")
    print("\n".join(f"    {field}: u32" for field in DERIVED))
    print("    emphasis: Option<u32> = .None")
    print("    authors: Option<[u32; 8]> = .None")
    print("}\n")
    print(f"priv const THEME_COUNT: u64 = {len(order)}")
    print(f"priv const BLOOD_RED: u64 = {order.index('Blood Red')}\n")
    print("/// The theme at `i`; out-of-range indexes give Catppuccin Mocha.")
    print("priv fn palette(i: u64) -> Palette {\n    match i {")
    for i, name in enumerate(order[1:] + order[:1], 1):
        colors = ", ".join("%s: 0x%02x%02x%02x" % (f, *out[name][f]) for f in FIELDS + DERIVED)
        colors += ", heading: 0x%02x%02x%02x" % out[name]["heading"]
        colors += ", inline_code: 0x%02x%02x%02x" % out[name]["inline_code"]
        syntax = ", ".join("%s: 0x%02x%02x%02x" % (f, *out[name][f]) for f in SYNTAX)
        colors += ", syntax: SyntaxPalette { " + syntax + " }"
        if "emphasis" in out[name]:
            colors += ", emphasis: .Some(0x%02x%02x%02x)" % out[name]["emphasis"]
            colors += ", authors: .Some([" + ", ".join("0x%02x%02x%02x" % out[name][c] for c in AUTHORS) + "])"
        print(f'        {i if i < len(order) else "_"} => Palette {{ name: "{name}", {colors} }}')
    print("    }\n}")
    for name in order:
        p = out[name]
        low = [f"{f} {contrast(p['text'], p[f]):.1f}" for f in ("bg", "sidebar", "panel") if contrast(p["text"], p[f]) < 4.5]
        note = f"  text below 4.5 on: {', '.join(low)}" if low else ""
        print(f"{name}: selected {contrast(p['text'], p['selected']):.2f}{note}", file=sys.stderr)


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--derive":
        write(generated(sys.argv[2]))
        return
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    write(imported(pathlib.Path(sys.argv[1])))


if __name__ == "__main__":
    main()
