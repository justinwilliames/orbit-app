#!/usr/bin/env python3
"""Rebuild assets/readme/drone-swarm.png from the frames the app ships.

Composites the full ten-character cast from each character's production
``mouth-0`` frame into colour-ringed rounded tiles with name + role labels.
Using the production frames is deliberate: the README cannot keep showing an
old master after the app has moved to a new cast. Run it after ANY cast change:

    python3 scripts/build-drone-swarm.py

Colours and roles are PARSED OUT OF Sources/Models/DroneRegistry.swift, not
copied into a table here. The previous version kept a hand-maintained CAST list
and it drifted exactly as you would expect: it had eight entries with no
Meridian, and a single-row layout that emitted a 1868px-wide strip while the
shipped asset was the 1256x1548 grid — so running it would have silently
regressed the README to an eight-drone lineup. Parsing the registry means a
recolour or a tenth drone cannot desync the art from the code.

Names, roles, colours, and membership come from DroneRegistry.swift. The only
hand-authored value is reading order.
"""

import re
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

REPO = Path(__file__).resolve().parent.parent
REGISTRY = REPO / "macos/Pulsar/Sources/Models/DroneRegistry.swift"
RESOURCES = REPO / "macos/Pulsar/Sources/Resources"

# Wide two-row layout: readable at GitHub's 640px README width while showing
# all ten current characters without a very tall page interruption.
COLS, ROWS = 5, 2
TILE = 280                  # portrait tile edge
RADIUS = 58                 # tile corner radius
BORDER = 4                  # ring width
GAP_EDGE = 75               # left/right/top inset
GAP_X = 50                  # horizontal gutter
ROW_PITCH = 400             # tile-top to tile-top
CANVAS_W = 2 * GAP_EDGE + COLS * TILE + (COLS - 1) * GAP_X
CANVAS_H = 820
BG = (18, 18, 27)           # sampled from the shipped asset
ROLE_GREY = (150, 150, 168)
NAME_DY, ROLE_DY = 18, 57   # label tops, relative to the tile's bottom edge
NAME_PT, ROLE_PT = 34, 22

# Reading order of the shipped asset. Every name must exist in the registry;
# a registry character missing from this list is a hard error.
ORDER = ["pulsar", "vector", "voyager", "sentinel", "nova",
         "nebula", "echo", "atlas", "iris", "meridian"]

OUT = REPO / "assets/readme/drone-swarm.png"


def parse_registry():
    """{category: (role, (r,g,b))} straight out of the Swift literals."""
    src = REGISTRY.read_text()
    out = {}
    for cat, role, r, g, b in re.findall(
        r'Drone\(category:\s*"([a-zA-Z0-9_]+)",\s*role:\s*"([^"]*)",\s*'
        r'color:\s*Color\(red:\s*([0-9.]+),\s*green:\s*([0-9.]+),\s*blue:\s*([0-9.]+)\)',
            src):
        out[cat] = (role, tuple(round(float(v) * 255) for v in (r, g, b)))
    out.pop("unknown", None)        # catch-all, not a cast member
    if not out:
        raise SystemExit(f"no Drone(...) entries parsed from {REGISTRY}")
    return out


def build_cast():
    reg = parse_registry()
    cast = []
    for cat in ORDER:
        if cat not in reg:
            raise SystemExit(f"{cat} is in ORDER but not in DroneRegistry.swift")
        role, colour = reg[cat]
        master = RESOURCES / f"{cat}-mouth-0.png"
        if not master.is_file():
            raise SystemExit(f"missing master portrait: {master}")
        cast.append((cat.capitalize(), role, colour, master))
    missing = sorted(set(reg) - set(ORDER))
    if missing:
        raise SystemExit(f"DroneRegistry has drones absent from this layout: {missing}")
    if len(cast) != COLS * ROWS:
        raise SystemExit(f"cast is {len(cast)}, grid holds {COLS * ROWS}")
    return cast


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


def rounded_tile(master: Path, colour) -> Image.Image:
    """Master portrait resized into a rounded square with a coloured ring."""
    img = Image.open(master).convert("RGB").resize((TILE, TILE), Image.LANCZOS)
    tile = Image.new("RGBA", (TILE, TILE), (0, 0, 0, 0))
    mask = Image.new("L", (TILE, TILE), 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, TILE - 1, TILE - 1], RADIUS, fill=255)
    tile.paste(img, (0, 0), mask)
    ImageDraw.Draw(tile).rounded_rectangle(
        [0, 0, TILE - 1, TILE - 1], RADIUS, outline=colour + (255,), width=BORDER)
    return tile


def main():
    cast = build_cast()
    im = Image.new("RGB", (CANVAS_W, CANVAS_H), BG)
    draw = ImageDraw.Draw(im)
    name_f, role_f = font(NAME_PT, bold=True), font(ROLE_PT)

    for i, (name, role, colour, master) in enumerate(cast):
        col, row = i % COLS, i // COLS
        x = GAP_EDGE + col * (TILE + GAP_X)
        y = 45 + row * ROW_PITCH
        tile = rounded_tile(master, colour)
        im.paste(tile, (x, y), tile)
        cx = x + TILE // 2
        for text, f, fill, dy in ((name, name_f, colour, NAME_DY),
                                  (role, role_f, ROLE_GREY, ROLE_DY)):
            w = draw.textlength(text, font=f)
            draw.text((cx - w / 2, y + TILE + dy), text, fill=fill, font=f)

    im.save(OUT)
    # The CI gate compares this manifest, not pixels: system fonts differ between
    # macOS versions, so a pixel diff went red on runners while the cast was right.
    import hashlib, json
    manifest = {"layout": {"canvas": [CANVAS_W, CANVAS_H], "cols": COLS, "rows": ROWS},
                "cast": [{"name": n, "role": r, "colour": list(c),
                          "frame": str(m.relative_to(REPO)),
                          "frame_sha256": hashlib.sha256(m.read_bytes()).hexdigest()}
                         for n, r, c, m in cast]}
    OUT.with_suffix(".cast.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"wrote {OUT} ({im.size[0]}x{im.size[1]}, {len(cast)} tiles, "
          f"{COLS}x{ROWS} grid)")
    for name, role, colour, master in cast:
        print(f"  {name:<9} {role:<13} rgb{colour}  {master.relative_to(REPO)}")


if __name__ == "__main__":
    main()
