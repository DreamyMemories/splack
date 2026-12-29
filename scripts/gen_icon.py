"""Build the macOS icon and in-app mark from resources/Logo.png on macOS."""

import subprocess
import tempfile
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter


RESOURCES = Path(__file__).resolve().parents[1] / "resources"


def app_icon(logo):
    # The visible macOS tile occupies 824 points of a 1024-point canvas.
    tile = 824
    scale = 4
    mask = Image.new("L", (tile * scale, tile * scale))
    corner = 265 * scale
    for y in range(tile * scale):
        d = max(0, 1 - (min(y, mask.height - 1 - y) + 0.5) / corner)
        x = round(corner * (1 - (1 - d**2.6) ** (1 / 2.6)))
        ImageDraw.Draw(mask).line((x, y, mask.width - x - 1, y), fill=255)
    mask = mask.resize((tile, tile), Image.Resampling.LANCZOS)
    face = logo.resize((tile, tile), Image.Resampling.LANCZOS).convert("RGBA")
    edge = ImageChops.subtract(mask, mask.filter(ImageFilter.MinFilter(5)))
    face.paste((255, 255, 255), mask=edge.point(lambda v: v // 7))
    face.putalpha(mask)
    shadow = Image.new("L", (1024, 1024))
    shadow.paste(mask, (100, 114))
    icon = Image.new("RGBA", shadow.size)
    icon.putalpha(shadow.filter(ImageFilter.GaussianBlur(16)).point(lambda v: v // 4))
    icon.alpha_composite(face, (100, 100))
    return icon


def main():
    with Image.open(RESOURCES / "Logo.png") as logo:
        icon = app_icon(logo)
    # The welcome screen doesn't need the transparent margin reserved for the Dock.
    mark = icon.crop((56, 56, 968, 968)).resize((192, 192), Image.Resampling.LANCZOS)
    mark.save(RESOURCES / "Mark.png", optimize=True)
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp) / "Splack.iconset"
        folder.mkdir()
        for size in (16, 32, 128, 256, 512):
            for density in (1, 2):
                pixels = size * density
                suffix = "@2x" if density == 2 else ""
                image = icon.resize((pixels, pixels), Image.Resampling.LANCZOS)
                image.save(folder / f"icon_{size}x{size}{suffix}.png", optimize=True)
        subprocess.run(
            ["iconutil", "-c", "icns", folder, "-o", RESOURCES / "Splack.icns"],
            check=True,
        )


if __name__ == "__main__":
    main()
