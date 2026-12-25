#!/usr/bin/env python3
"""Generate the KoniX Warshati icon set (requires Pillow).

Design: sidebar brand mark (white bold "W" on Silwane blue #1d4ed8,
gradient #3b82f6 -> #1d4ed8 from app/src/styles/components.css) on a
rounded square, with a small wrench badge bottom-right. Sizes <= 32px
use a simplified variant (bolder W, no badge) so the glyph stays
readable in the Windows taskbar / title bar.

Outputs (next to this script):
  icon-1024.png   source master (kept in repo)
  icon.png        512x512
  128x128@2x.png  256x256
  128x128.png
  32x32.png
  icon.ico        PNG-compressed ICO: 16/24/32/48/64/128/256

Run: python3 generate_icons.py
"""
import io
import struct
from pathlib import Path

from PIL import Image, ImageDraw

HERE = Path(__file__).resolve().parent
SS = 4  # supersampling factor

TOP = (0x3B, 0x82, 0xF6)      # Silwane gradient start
BOTTOM = (0x1D, 0x4E, 0xD8)   # Silwane brand blue / gradient end
BADGE = (0x17, 0x2E, 0x6E)    # deep blue badge behind the wrench
WHITE = (255, 255, 255, 255)


def _gradient(size):
    """Diagonal (top-left -> bottom-right) linear gradient."""
    small = Image.new("RGB", (256, 256))
    px = small.load()
    for y in range(256):
        for x in range(256):
            t = (x + y) / 510.0
            px[x, y] = tuple(round(TOP[i] + (BOTTOM[i] - TOP[i]) * t) for i in range(3))
    return small.resize((size, size), Image.BICUBIC).convert("RGBA")


def _wrench(size):
    """White open-end wrench silhouette on transparent, pointing up-right."""
    layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    cx, cy = size * 0.50, size * 0.50
    # Handle: rounded bar from centre down-left.
    hw = size * 0.085
    d.line([(cx - size * 0.30, cy + size * 0.30), (cx + size * 0.10, cy - size * 0.10)],
           fill=WHITE, width=int(hw * 2))
    for ex, ey in [(cx - size * 0.30, cy + size * 0.30)]:
        d.ellipse([ex - hw, ey - hw, ex + hw, ey + hw], fill=WHITE)
    # Head: ring at top-right with an open jaw wedge cut out.
    hx, hy, hr = cx + size * 0.20, cy - size * 0.20, size * 0.21
    d.ellipse([hx - hr, hy - hr, hx + hr, hy + hr], fill=WHITE)
    ir = hr * 0.52
    d.ellipse([hx - ir, hy - ir, hx + ir, hy + ir], fill=(0, 0, 0, 0))
    # Jaw opening towards top-right (45 degrees).
    d.polygon([(hx, hy),
               (hx + hr * 1.6, hy - hr * 0.15),
               (hx + hr * 0.15, hy - hr * 1.6)], fill=(0, 0, 0, 0))
    return layer


def draw_icon(target, simplified=False):
    """Render the icon at `target` px via a supersampled master."""
    size = target * SS if target <= 256 else target
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        [0, 0, size - 1, size - 1], radius=size * 0.22, fill=255)
    img.paste(_gradient(size), (0, 0), mask)
    d = ImageDraw.Draw(img)
    # Subtle inner highlight border.
    d.rounded_rectangle([size * 0.012, size * 0.012, size * 0.988, size * 0.988],
                        radius=size * 0.21, outline=(255, 255, 255, 70),
                        width=max(1, int(size * 0.012)))

    # Bold white W as a thick polyline with round joints/caps.
    if simplified:  # <=32px: bigger, bolder, no badge
        pts = [(0.17, 0.26), (0.335, 0.74), (0.50, 0.40), (0.665, 0.74), (0.83, 0.26)]
        stroke = 0.135
    else:
        pts = [(0.20, 0.27), (0.345, 0.71), (0.475, 0.41), (0.605, 0.71), (0.75, 0.27)]
        stroke = 0.115
    xy = [(x * size, y * size) for x, y in pts]
    w = stroke * size
    d.line(xy, fill=WHITE, width=int(w), joint="curve")
    for x, y in xy:  # round caps/joints (PIL line caps are square)
        d.ellipse([x - w / 2, y - w / 2, x + w / 2, y + w / 2], fill=WHITE)

    if not simplified:
        # Wrench badge, bottom-right, overlapping the W's right leg.
        bcx, bcy, br = size * 0.745, size * 0.745, size * 0.185
        d.ellipse([bcx - br, bcy - br, bcx + br, bcy + br], fill=BADGE + (255,))
        d.ellipse([bcx - br, bcy - br, bcx + br, bcy + br],
                  outline=WHITE, width=max(1, int(size * 0.022)))
        wrench = _wrench(int(br * 1.55))
        img.alpha_composite(wrench, (int(bcx - wrench.width / 2),
                                     int(bcy - wrench.height / 2)))

    if size != target:
        img = img.resize((target, target), Image.LANCZOS)
    return img


def write_ico(path, images):
    """Multi-size ICO with PNG-compressed entries (Vista+ / all modern Windows)."""
    blobs = []
    for im in images:
        buf = io.BytesIO()
        im.save(buf, "PNG", optimize=True)
        blobs.append((im.width, buf.getvalue()))
    header = struct.pack("<HHH", 0, 1, len(blobs))
    offset = len(header) + 16 * len(blobs)
    entries, data = b"", b""
    for size, blob in blobs:
        entries += struct.pack("<BBBBHHII", size % 256, size % 256, 0, 0,
                               1, 32, len(blob), offset)
        data += blob
        offset += len(blob)
    path.write_bytes(header + entries + data)


def main():
    master = draw_icon(1024)
    master.save(HERE / "icon-1024.png", optimize=True)
    for name, size in [("icon.png", 512), ("128x128@2x.png", 256),
                       ("128x128.png", 128), ("32x32.png", 32)]:
        draw_icon(size, simplified=size <= 32).save(HERE / name, optimize=True)
    ico_sizes = [16, 24, 32, 48, 64, 128, 256]
    write_ico(HERE / "icon.ico",
              [draw_icon(s, simplified=s <= 32) for s in ico_sizes])
    print("wrote icon-1024.png icon.png 128x128@2x.png 128x128.png 32x32.png icon.ico",
          ico_sizes)


if __name__ == "__main__":
    main()
