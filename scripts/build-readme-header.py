#!/usr/bin/env python3
"""Build the README hero from Pulsar's current app icon and shipped portrait."""

from pathlib import Path
from PIL import Image, ImageDraw, ImageFilter, ImageFont

REPO = Path(__file__).resolve().parent.parent
RESOURCES = REPO / "macos/Pulsar/Sources/Resources"
OUT = REPO / "assets/readme/pulsar-header.png"

W, H = 1280, 480
INK = (247, 247, 250)
MUTED = (181, 181, 199)
INDIGO = (99, 102, 241)


def font(size: int, bold: bool = False):
    for path, idx in [
        ("/System/Library/Fonts/HelveticaNeue.ttc", 1 if bold else 0),
        ("/System/Library/Fonts/Helvetica.ttc", 1 if bold else 0),
    ]:
        try:
            return ImageFont.truetype(path, size, index=idx)
        except Exception:
            continue
    return ImageFont.load_default()


def rounded_portrait(path: Path, size: int) -> Image.Image:
    art = Image.open(path).convert("RGB").resize((size, size), Image.Resampling.LANCZOS)
    mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, size - 1, size - 1), radius=66, fill=255)
    tile = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    tile.paste(art, (0, 0), mask)
    ImageDraw.Draw(tile).rounded_rectangle(
        (2, 2, size - 3, size - 3), radius=66, outline=INDIGO + (255,), width=5
    )
    return tile


def main():
    im = Image.new("RGBA", (W, H), (13, 13, 22, 255))
    px = im.load()
    for y in range(H):
        for x in range(W):
            glow = max(0.0, 1.0 - ((x - 980) ** 2 + (y - 240) ** 2) ** 0.5 / 680)
            px[x, y] = (
                int(13 + 18 * glow), int(13 + 19 * glow), int(22 + 45 * glow), 255
            )

    icon = Image.open(RESOURCES / "AppIcon.icns").convert("RGBA").resize(
        (116, 116), Image.Resampling.LANCZOS
    )
    im.alpha_composite(icon, (100, 94))

    draw = ImageDraw.Draw(im)
    title = font(94, bold=True)
    subtitle = font(35)
    meta = font(24, bold=True)
    draw.text((250, 88), "Pulsar", font=title, fill=INK)
    draw.text((104, 244), "Hear when your coding agent is done.", font=subtitle, fill=INK)
    draw.text((104, 305), "CLAUDE CODE  +  CODEX   •   LOCAL VOICE   •   macOS",
              font=meta, fill=MUTED)

    portrait = rounded_portrait(RESOURCES / "pulsar-mouth-0.png", 330)
    glow = Image.new("RGBA", (430, 430), (0, 0, 0, 0))
    gmask = Image.new("L", (430, 430), 0)
    ImageDraw.Draw(gmask).ellipse((50, 50, 380, 380), fill=180)
    glow.paste(INDIGO + (145,), (0, 0), gmask)
    im.alpha_composite(glow.filter(ImageFilter.GaussianBlur(40)), (820, 25))
    im.alpha_composite(portrait, (870, 75))

    im.convert("RGB").save(OUT, "PNG", optimize=True)
    print(f"wrote {OUT} ({W}x{H})")


if __name__ == "__main__":
    main()
