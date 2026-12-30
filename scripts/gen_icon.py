"""Build the macOS icon and in-app mark from resources/Logo.png on macOS."""

import io
import struct
import subprocess
import tempfile
import zlib
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter


RESOURCES = Path(__file__).resolve().parents[1] / "resources"


def png_chunks(data):
    pos = 8
    while pos < len(data):
        length, kind = struct.unpack(">I4s", data[pos:pos + 8])
        yield kind, data[pos + 8:pos + 8 + length]
        pos += 12 + length


def png_chunk(kind, data):
    crc = zlib.crc32(kind + data) & 0xFFFFFFFF
    return struct.pack(">I4s", len(data), kind) + data + struct.pack(">I", crc)


def recompress_png(payload):
    # Keep the original IHDR and color/profile chunks; only replace the pixel stream.
    original = list(png_chunks(payload))
    image = Image.open(io.BytesIO(payload))
    encoded = io.BytesIO()
    image.save(encoded, format="PNG", optimize=True, compress_level=9)
    idat = [data for kind, data in png_chunks(encoded.getvalue()) if kind == b"IDAT"]
    out = bytearray(b"\x89PNG\r\n\x1a\n")
    for kind, data in original:
        if kind == b"IHDR":
            out += png_chunk(kind, data)
            break
    for kind, data in original:
        if kind not in (b"IHDR", b"IDAT", b"IEND"):
            out += png_chunk(kind, data)
    for data in idat:
        out += png_chunk(b"IDAT", data)
    out += png_chunk(b"IEND", b"")
    return bytes(out)


def optimize_icns(path):
    data = path.read_bytes()
    magic, total = struct.unpack(">4sI", data[:8])
    if magic != b"icns" or total != len(data):
        raise ValueError(f"{path} is not a valid ICNS file")
    body = bytearray()
    pos = 8
    while pos < len(data):
        kind, length = struct.unpack(">4sI", data[pos:pos + 8])
        payload = data[pos + 8:pos + length]
        if payload[:8] == b"\x89PNG\r\n\x1a\n":
            payload = recompress_png(payload)
        body += struct.pack(">4sI", kind, len(payload) + 8) + payload
        pos += length
    path.write_bytes(struct.pack(">4sI", b"icns", len(body) + 8) + body)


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
    mark.save(RESOURCES / "Mark.png", optimize=True, compress_level=9)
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
    optimize_icns(RESOURCES / "Splack.icns")


if __name__ == "__main__":
    main()
