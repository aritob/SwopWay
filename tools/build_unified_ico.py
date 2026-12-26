# -*- coding: utf-8 -*-
"""Generate official transparent monochrome brand icons and the diagonal 45-degree
unified app.ico (top-left GPT/Codex dark, bottom-right Claude orange).

Requires Python 3.12 + Pillow (asset-generation time only; not a runtime dependency).

Usage:
    python tools/build_unified_ico.py
    python tools/build_unified_ico.py --codex-png <path> --claude-png <path>
"""
from __future__ import annotations

import argparse
import os
import struct
import subprocess
from pathlib import Path
from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parent.parent
SIZES = [16, 20, 24, 32, 40, 48, 64, 72, 80, 96, 128, 256]
CANVAS = 1024
CORNER_RADIUS = int(round(CANVAS * 0.22))  # ~224px on 1024 canvas
GPT_BG = (0x18, 0x18, 0x1B, 255)
CLAUDE_BG = (0xD9, 0x77, 0x57, 255)


def _find_msix_png(name_filter: str, rel_path: str) -> Path:
    ps = (
        f"(Get-AppxPackage | Where-Object {{ $_.Name -eq '{name_filter}' }} "
        "| Select-Object -First 1 -ExpandProperty InstallLocation)"
    )
    out = subprocess.check_output(
        ["powershell.exe", "-NoProfile", "-Command", ps],
        text=True,
        stderr=subprocess.DEVNULL,
    ).strip()
    if not out:
        raise FileNotFoundError(f"Could not locate MSIX package: {name_filter}")
    candidate = Path(out) / rel_path
    if not candidate.is_file():
        raise FileNotFoundError(f"Icon asset not found: {candidate}")
    return candidate


def _extract_claude_starburst(src_png: Path) -> Image.Image:
    """Extract a crisp pure-white RGBA transparent starburst from Claude's
    Square44x44Logo.targetsize-256_altform-unplated.png.
    Uses linear projection onto the background->white vector so anti-aliased
    edges remain silky smooth with zero orange halo.
    """
    im = Image.open(src_png).convert("RGBA")
    w, h = im.size
    px = im.load()

    # Sample background color from known pure-orange corner-ish areas (avoid transparent corners)
    samples = []
    for x, y in [(w // 4, 24), (3 * w // 4, 24), (24, h // 2), (w - 24, h // 2)]:
        r, g, b, a = px[x, y]
        if a > 240:
            samples.append((r, g, b))
    if samples:
        bg_r = sum(c[0] for c in samples) / len(samples)
        bg_g = sum(c[1] for c in samples) / len(samples)
        bg_b = sum(c[2] for c in samples) / len(samples)
    else:
        bg_r, bg_g, bg_b = 217.0, 119.0, 87.0

    # Target white (the official starburst has a subtle warm tint toward edges)
    fg_r, fg_g, fg_b = 250.0, 244.0, 241.0
    vr, vg, vb = fg_r - bg_r, fg_g - bg_g, fg_b - bg_b
    vlen2 = vr * vr + vg * vg + vb * vb

    out = Image.new("RGBA", (w, h), (255, 255, 255, 0))
    opx = out.load()
    margin = max(8, w // 16)
    for y in range(margin, h - margin):
        for x in range(margin, w - margin):
            r, g, b, a = px[x, y]
            if a < 16:
                continue
            # Project onto bg->fg vector
            t = ((r - bg_r) * vr + (g - bg_g) * vg + (b - bg_b) * vb) / vlen2
            if t <= 0.04:
                continue
            # Clamp and keep smooth anti-aliasing near edge, solidify interior
            alpha = max(0.0, min(1.0, (t - 0.04) / 0.78))
            opx[x, y] = (255, 255, 255, int(round(alpha * 255)))
    return out


def _extract_codex_knot(src_png: Path) -> Image.Image:
    """Ensure pure-white RGB with original crisp alpha channel."""
    im = Image.open(src_png).convert("RGBA")
    w, h = im.size
    px = im.load()
    out = Image.new("RGBA", (w, h), (255, 255, 255, 0))
    opx = out.load()
    for y in range(h):
        for x in range(w):
            _, _, _, a = px[x, y]
            if a > 0:
                opx[x, y] = (255, 255, 255, a)
    return out


def _normalize_monochrome(img: Image.Image, target_size: int = 256, content_ratio: float = 0.88) -> Image.Image:
    """Crop to alpha bounding box and center cleanly on a square transparent canvas."""
    bbox = img.getbbox()
    if not bbox:
        raise ValueError("Source monochrome icon is completely empty.")
    cropped = img.crop(bbox)
    cw, ch = cropped.size
    max_side = int(round(target_size * content_ratio))
    scale = max_side / max(cw, ch)
    nw = max(1, int(round(cw * scale)))
    nh = max(1, int(round(ch * scale)))
    resized = cropped.resize((nw, nh), Image.Resampling.LANCZOS)
    canvas = Image.new("RGBA", (target_size, target_size), (255, 255, 255, 0))
    ox = (target_size - nw) // 2
    oy = (target_size - nh) // 2
    canvas.paste(resized, (ox, oy), resized)
    return canvas


def _build_diagonal_icon(codex_white: Image.Image, claude_white: Image.Image) -> Image.Image:
    """Compose the 1024x1024 rounded-square diagonal-split icon:
    - Upper-left triangle (x + y < CANVAS): #18181B + white OpenAI knot
    - Lower-right triangle (x + y > CANVAS): #D97757 + white Claude starburst
    """
    # Place each monochrome glyph full-size in the center slightly biased or crisp centered
    # so the upper-left knot & lower-right starburst read clearly at both 256px and 24px.
    glyph_scale = 0.72
    gs = int(round(CANVAS * glyph_scale))
    codex_big = codex_white.resize((gs, gs), Image.Resampling.LANCZOS)
    claude_big = claude_white.resize((gs, gs), Image.Resampling.LANCZOS)
    pad = (CANVAS - gs) // 2

    gpt_layer = Image.new("RGBA", (CANVAS, CANVAS), GPT_BG)
    gpt_layer.alpha_composite(codex_big, (pad, pad))

    claude_layer = Image.new("RGBA", (CANVAS, CANVAS), CLAUDE_BG)
    claude_layer.alpha_composite(claude_big, (pad, pad))

    # Build smooth 45-degree diagonal mask: 255 -> claude (bottom-right), 0 -> gpt (top-left)
    # Anti-aliasing width: ~2.0 px at 1024 canvas
    diag = Image.new("L", (CANVAS, CANVAS), 0)
    dpx = diag.load()
    aa = 1.5
    inv_sqrt2 = 0.7071067811865476
    for y in range(CANVAS):
        # Signed distance from x + y = CANVAS (positive -> lower-right)
        base = y - CANVAS
        for x in range(CANVAS):
            dist = (x + base) * inv_sqrt2
            if dist <= -aa:
                continue
            elif dist >= aa:
                dpx[x, y] = 255
            else:
                dpx[x, y] = int(round(((dist + aa) / (2.0 * aa)) * 255))

    combined = Image.composite(claude_layer, gpt_layer, diag)

    # Smooth rounded-rectangle outer mask (draw at 2x then downsample for ultra-crisp corners)
    mask_2x = Image.new("L", (CANVAS * 2, CANVAS * 2), 0)
    draw = ImageDraw.Draw(mask_2x)
    draw.rounded_rectangle(
        [0, 0, CANVAS * 2 - 1, CANVAS * 2 - 1],
        radius=CORNER_RADIUS * 2,
        fill=255,
    )
    outer_mask = mask_2x.resize((CANVAS, CANVAS), Image.Resampling.LANCZOS)
    combined.putalpha(outer_mask)
    return combined


def _bmp_entry(img: Image.Image) -> bytes:
    w, h = img.size
    px = img.convert("RGBA").load()
    rows = []
    for y in range(h - 1, -1, -1):
        row = bytearray()
        for x in range(w):
            r, g, b, a = px[x, y]
            row += bytes((b, g, r, a))
        rows.append(bytes(row))
    pixel_data = b"".join(rows)
    mask_row = ((w + 31) // 32) * 4
    mask = b"\x00" * (mask_row * h)
    header = struct.pack(
        "<IiiHHIIiiII", 40, w, h * 2, 1, 32, 0, len(pixel_data) + len(mask), 0, 0, 0, 0
    )
    return header + pixel_data + mask


def _write_ico(images: dict[int, Image.Image], out_path: Path) -> None:
    items = sorted(images.items())
    entries, blobs = [], []
    offset = 6 + 16 * len(items)
    for size, img in items:
        data = _bmp_entry(img)
        entries.append(
            struct.pack(
                "<BBBBHHII",
                0 if size >= 256 else size,
                0 if size >= 256 else size,
                0,
                0,
                1,
                32,
                len(data),
                offset,
            )
        )
        blobs.append(data)
        offset += len(data)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with open(out_path, "wb") as f:
        f.write(struct.pack("<HHH", 0, 1, len(items)))
        for e in entries:
            f.write(e)
        for b in blobs:
            f.write(b)


def main() -> None:
    parser = argparse.ArgumentParser(description="Build unified icons from official MSIX assets.")
    parser.add_argument("--codex-png", type=Path, help="Path to OpenAI.Codex unplated 256px PNG.")
    parser.add_argument("--claude-png", type=Path, help="Path to Claude unplated 256px PNG.")
    parser.add_argument("--ico-out", type=Path, default=ROOT / "src" / "tray" / "app.ico")
    parser.add_argument("--assets-out", type=Path, default=ROOT / "src" / "native-ui" / "Assets")
    parser.add_argument(
        "--preview-dir",
        type=Path,
        default=ROOT / "docs" / "005-双品牌拼接图标与Codex设置体验对齐" / "附件",
    )
    args = parser.parse_args()

    codex_src = args.codex_png or _find_msix_png(
        "OpenAI.Codex", r"assets\Square44x44Logo.targetsize-256_altform-unplated.png"
    )
    claude_src = args.claude_png or _find_msix_png(
        "Claude", r"assets\Square44x44Logo.targetsize-256_altform-unplated.png"
    )

    codex_raw = _extract_codex_knot(codex_src)
    claude_raw = _extract_claude_starburst(claude_src)

    codex_norm = _normalize_monochrome(codex_raw, 256, content_ratio=0.88)
    claude_norm = _normalize_monochrome(claude_raw, 256, content_ratio=0.88)

    args.assets_out.mkdir(parents=True, exist_ok=True)
    codex_out = args.assets_out / "codex-icon.png"
    claude_out = args.assets_out / "claude-icon.png"
    codex_norm.save(codex_out, "PNG")
    claude_norm.save(claude_out, "PNG")

    master = _build_diagonal_icon(codex_raw, claude_raw)
    ico_images = {s: master.resize((s, s), Image.Resampling.LANCZOS) for s in SIZES}
    _write_ico(ico_images, args.ico_out)

    args.preview_dir.mkdir(parents=True, exist_ok=True)
    ico_images[256].save(args.preview_dir / "app-icon-256.png", "PNG")
    ico_images[24].save(args.preview_dir / "app-icon-24.png", "PNG")
    # Save a nearest-neighbor enlarged 24px preview for visual inspection
    ico_images[24].resize((192, 192), Image.Resampling.NEAREST).save(
        args.preview_dir / "app-icon-24-zoom.png", "PNG"
    )

    back = Image.open(args.ico_out)
    print(f"Wrote {args.ico_out}: {os.path.getsize(args.ico_out)} bytes, sizes={sorted(back.info['sizes'])}")
    print(f"Wrote {codex_out}: {os.path.getsize(codex_out)} bytes")
    print(f"Wrote {claude_out}: {os.path.getsize(claude_out)} bytes")
    print(f"Wrote previews to {args.preview_dir}")


if __name__ == "__main__":
    main()
