# /// script
# dependencies = ["ds-store==1.3.1", "mac-alias==2.2.2", "pillow==13.0.0"]
# ///
"""Draw the disk image background and write its Finder layout on macOS.

Packaging only copies the two files in resources/dmg/. Run this after changing the design.

DS_Store holds the window frame, icon positions and an alias to the background. The alias uses
fixed dates and no file IDs, so macOS finds the background by volume name and path. It therefore
works in every image whose volume is named "Splack" and contains .background/background.tiff.
"""

import datetime
import subprocess
import tempfile
from pathlib import Path

from ds_store import DSStore
from mac_alias import ALIAS_EJECTABLE_DISK, ALIAS_KIND_FILE, ALIAS_NO_CNID
from mac_alias import Alias, TargetInfo, VolumeInfo
from PIL import Image, ImageDraw


OUTPUT = Path(__file__).resolve().parents[1] / "resources" / "dmg"
VOLUME = "Splack"
WIDTH, HEIGHT = 640, 400
TITLE_BAR = 28
ICON = 128
APP = (170, 190)
APPLICATIONS = (470, 190)
# Finder labels can be black or white. Both keep at least 4.5:1 contrast on this red.
RED = (204, 70, 76)


def background(scale):
    # Draw oversized, then reduce for smooth edges.
    s = scale * 4
    image = Image.new("RGB", (WIDTH * s, HEIGHT * s), RED)
    draw = ImageDraw.Draw(image)
    y, left, right, head, stroke = APP[1], 276, 364, 24, 10
    lines = [
        [(left, y), (right, y)],
        [(right - head, y - head), (right, y), (right - head, y + head)],
    ]
    for line in lines:
        points = [(x * s, y * s) for x, y in line]
        draw.line(points, fill="white", width=stroke * s)
        r = stroke * s / 2
        for x, cy in points:
            draw.ellipse((x - r, cy - r, x + r, cy + r), fill="white")
    return image.resize((WIDTH * scale, HEIGHT * scale), Image.Resampling.LANCZOS)


def background_alias():
    date = datetime.datetime(2026, 1, 1, tzinfo=datetime.timezone.utc)
    volume = VolumeInfo(
        VOLUME, date, b"H+", ALIAS_EJECTABLE_DISK, 0, b"\0\0", posix_path=f"/Volumes/{VOLUME}"
    )
    target = TargetInfo(
        ALIAS_KIND_FILE,
        "background.tiff",
        ALIAS_NO_CNID,
        ALIAS_NO_CNID,
        date,
        b"\0\0\0\0",
        b"\0\0\0\0",
        folder_name=".background",
        carbon_path=f"{VOLUME}:.background:\0background.tiff",
        posix_path="/.background/background.tiff",
    )
    return Alias(volume=volume, target=target).to_bytes()


def main():
    OUTPUT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        files = [Path(tmp) / "background.png", Path(tmp) / "background@2x.png"]
        for scale, file in enumerate(files, 1):
            background(scale).save(file, dpi=(72 * scale, 72 * scale))
        subprocess.run(
            ["tiffutil", "-cathidpicheck", *files, "-out", OUTPUT / "background.tiff"],
            check=True,
        )

    layout = OUTPUT / "DS_Store"
    layout.unlink(missing_ok=True)
    with DSStore.open(str(layout), "w+") as store:
        store["."]["vSrn"] = ("long", 1)
        # Finder measures y from the bottom. This centers the window on a 1440 x 900 screen.
        store["."]["bwsp"] = {
            "WindowBounds": f"{{{{400, 236}}, {{{WIDTH}, {HEIGHT + TITLE_BAR}}}}}",
            "ContainerShowSidebar": False,
            "ShowPathbar": False,
            "ShowSidebar": False,
            "ShowStatusBar": False,
            "ShowTabView": False,
            "ShowToolbar": False,
        }
        store["."]["icvp"] = {
            "viewOptionsVersion": 1,
            "arrangeBy": "none",
            "backgroundType": 2,
            "backgroundImageAlias": background_alias(),
            "backgroundColorRed": 1.0,
            "backgroundColorGreen": 1.0,
            "backgroundColorBlue": 1.0,
            "gridOffsetX": 0.0,
            "gridOffsetY": 0.0,
            "gridSpacing": 100.0,
            "iconSize": float(ICON),
            "labelOnBottom": True,
            "scrollPositionX": 0.0,
            "scrollPositionY": 0.0,
            "showIconPreview": True,
            "showItemInfo": False,
            "textSize": 14.0,
        }
        store["."]["icvl"] = ("type", b"icnv")
        store["Splack.app"]["Iloc"] = APP
        store["Applications"]["Iloc"] = APPLICATIONS


if __name__ == "__main__":
    main()
