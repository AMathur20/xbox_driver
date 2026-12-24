#!/usr/bin/env python3
"""Clean-room original icon pack generator for Control4 xbox_driver.

Generates crisp, 4x-supersampled geometric console and controller icons
(PNG and GIF) at the exact paths and pixel dimensions required by
driver.xml and Control4 OS 3.4.1+ / OS 4 Navigator & Composer Pro.

Zero external binary assets or trademarked logos are copied or referenced.
"""

from __future__ import annotations

import argparse
import math
import os
import sys
from pathlib import Path
from typing import Dict, List, Tuple

from PIL import Image, ImageDraw, ImageFilter

# ---------------------------------------------------------------------------
# Color Palette (Original Dark Obsidian & Emerald Gaming Theme)
# ---------------------------------------------------------------------------
BG_TOP = (24, 30, 36, 255)
BG_BOTTOM = (11, 14, 18, 255)
BG_SLATE_TOP = (30, 38, 46, 255)
BG_SLATE_BOTTOM = (14, 18, 24, 255)

EMERALD_DARK = (14, 110, 26, 255)
EMERALD_CORE = (22, 168, 56, 255)
EMERALD_BRIGHT = (52, 224, 108, 255)
EMERALD_GLOW = (40, 210, 96, 110)

PAD_BODY = (38, 45, 54, 255)
PAD_BODY_LIGHT = (56, 66, 78, 255)
PAD_STROKE = (82, 95, 110, 255)
PAD_WELL = (20, 25, 31, 255)

BTN_A = (46, 204, 113, 255)   # Green
BTN_B = (231, 76, 60, 255)    # Red
BTN_X = (52, 152, 219, 255)   # Blue
BTN_Y = (241, 196, 15, 255)   # Amber

TOWER_FRONT = (32, 37, 44, 255)
TOWER_SIDE = (20, 24, 29, 255)
TOWER_TOP = (44, 51, 60, 255)
TOWER_EDGE = (70, 80, 92, 255)

SERIES_S_BODY = (235, 240, 246, 255)
SERIES_S_SHADE = (208, 216, 226, 255)
SERIES_S_EDGE = (176, 188, 202, 255)
SERIES_S_VENT = (26, 31, 38, 255)
SERIES_S_VENT_RING = (52, 60, 70, 255)

WHITE = (245, 248, 252, 255)
SUBTLE_WHITE = (255, 255, 255, 36)

# Expected outputs relative to src/xbox_driver/www/icons/
EXPECTED_SPECS: List[Tuple[str, str, Tuple[int, int]]] = [
    ("device_sm.gif", "GIF", (16, 16)),
    ("device_lg.gif", "GIF", (32, 32)),
    ("70x70/xbox.png", "PNG", (70, 70)),
    ("90x90/xbox.png", "PNG", (90, 90)),
    ("300x300/xbox.png", "PNG", (300, 300)),
    ("70x70/xbox_series_x.png", "PNG", (70, 70)),
    ("90x90/xbox_series_x.png", "PNG", (90, 90)),
    ("300x300/xbox_series_x.png", "PNG", (300, 300)),
    ("70x70/xbox_series_s.png", "PNG", (70, 70)),
    ("90x90/xbox_series_s.png", "PNG", (90, 90)),
    ("300x300/xbox_series_s.png", "PNG", (300, 300)),
    ("tabs/70x70/xbox_playing.png", "PNG", (70, 70)),
    ("tabs/90x90/xbox_playing.png", "PNG", (90, 90)),
    ("tabs/300x300/xbox_playing.png", "PNG", (300, 300)),
]

MASTER_SIZE = 1024


def lerp_color(
    c1: Tuple[int, int, int, int],
    c2: Tuple[int, int, int, int],
    t: float,
) -> Tuple[int, int, int, int]:
    t = max(0.0, min(1.0, t))
    return (
        int(c1[0] + (c2[0] - c1[0]) * t),
        int(c1[1] + (c2[1] - c1[1]) * t),
        int(c1[2] + (c2[2] - c1[2]) * t),
        int(c1[3] + (c2[3] - c1[3]) * t),
    )


def make_rounded_tile(
    size: int,
    top_col: Tuple[int, int, int, int],
    bot_col: Tuple[int, int, int, int],
    border_col: Tuple[int, int, int, int],
    border_width: int = 18,
    glow_center: Tuple[float, float] = (0.5, 0.28),
    glow_radius_ratio: float = 0.55,
    glow_color: Tuple[int, int, int, int] = (24, 180, 68, 75),
) -> Image.Image:
    """Create a rounded obsidian squircle tile with gradient, ambient glow, and crisp rim."""
    pad = int(size * 0.045)
    radius = int(size * 0.21)

    # Vertical gradient fill
    grad = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    gdraw = ImageDraw.Draw(grad)
    for y in range(size):
        col = lerp_color(top_col, bot_col, y / max(1, size - 1))
        gdraw.line([(0, y), (size, y)], fill=col)

    # Soft radial ambient emerald glow inside tile
    glow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    glow_draw = ImageDraw.Draw(glow)
    cx = int(size * glow_center[0])
    cy = int(size * glow_center[1])
    gr = int(size * glow_radius_ratio)
    glow_draw.ellipse([cx - gr, cy - gr, cx + gr, cy + gr], fill=glow_color)
    glow = glow.filter(ImageFilter.GaussianBlur(radius=int(size * 0.14)))
    grad = Image.alpha_composite(grad, glow)

    # Mask to rounded rectangle
    mask = Image.new("L", (size, size), 0)
    mdraw = ImageDraw.Draw(mask)
    mdraw.rounded_rectangle(
        [pad, pad, size - pad, size - pad],
        radius=radius,
        fill=255,
    )
    tile = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    tile.paste(grad, (0, 0), mask)

    # Subtle top highlight and outer emerald rim
    overlay = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    odraw = ImageDraw.Draw(overlay)
    odraw.rounded_rectangle(
        [pad + border_width, pad + border_width, size - pad - border_width, size - pad - border_width],
        radius=max(4, radius - border_width),
        outline=SUBTLE_WHITE,
        width=max(2, border_width // 3),
    )
    odraw.rounded_rectangle(
        [pad, pad, size - pad, size - pad],
        radius=radius,
        outline=border_col,
        width=border_width,
    )
    return Image.alpha_composite(tile, overlay)


def draw_controller_emblem(
    img: Image.Image,
    cx: float,
    cy: float,
    scale: float,
    active_glow: bool = False,
) -> Image.Image:
    """Draw an original stylized wireless gamepad silhouette centered at (cx, cy)."""
    size = img.size[0]
    layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    draw = ImageDraw.Draw(layer)

    def pt(dx: float, dy: float) -> Tuple[float, float]:
        return (cx + dx * scale, cy + dy * scale)

    # Drop shadow beneath controller
    shadow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    sdraw = ImageDraw.Draw(shadow)

    # Left and right angled grips + central bridge (symmetric clean geometric form)
    left_grip = [
        pt(-0.41, -0.18),
        pt(-0.18, -0.24),
        pt(-0.15, 0.14),
        pt(-0.34, 0.36),
        pt(-0.46, 0.28),
        pt(-0.48, 0.02),
    ]
    right_grip = [
        pt(0.41, -0.18),
        pt(0.18, -0.24),
        pt(0.15, 0.14),
        pt(0.34, 0.36),
        pt(0.46, 0.28),
        pt(0.48, 0.02),
    ]

    # Build unified smooth silhouette via circles + bridge polygons
    def draw_body(target: ImageDraw.ImageDraw, col: Tuple[int, int, int, int], dy_off: float = 0.0) -> None:
        oy = dy_off * scale
        # Shoulders / upper lobes
        r_top = 0.21 * scale
        for sx in (-0.25, 0.25):
            bx, by = pt(sx, -0.09)
            target.ellipse([bx - r_top, by - r_top + oy, bx + r_top, by + r_top + oy], fill=col)
        # Lower grip tips
        r_bot = 0.115 * scale
        for sx in (-0.365, 0.365):
            bx, by = pt(sx, 0.245)
            target.ellipse([bx - r_bot, by - r_bot + oy, bx + r_bot, by + r_bot + oy], fill=col)
        # Connect shoulder lobes to grip tips
        for poly in (left_grip, right_grip):
            shifted = [(x, y + oy) for x, y in poly]
            target.polygon(shifted, fill=col)
        # Central chassis bridge
        x0, y0 = pt(-0.26, -0.25)
        x1, y1 = pt(0.26, 0.14)
        target.rounded_rectangle([x0, y0 + oy, x1, y1 + oy], radius=int(0.08 * scale), fill=col)

    draw_body(sdraw, (0, 0, 0, 150), dy_off=0.045)
    shadow = shadow.filter(ImageFilter.GaussianBlur(radius=int(0.045 * scale)))
    img = Image.alpha_composite(img, shadow)

    # Outer edge highlight then inner body fill
    draw_body(draw, PAD_STROKE, dy_off=-0.008)
    draw_body(draw, PAD_BODY, dy_off=0.0)

    # Subtle upper sheen band on central bridge
    sx0, sy0 = pt(-0.22, -0.22)
    sx1, sy1 = pt(0.22, -0.10)
    draw.rounded_rectangle([sx0, sy0, sx1, sy1], radius=int(0.05 * scale), fill=PAD_BODY_LIGHT)

    # Bumper accents above shoulders
    bmp_h = 0.042 * scale
    for sx in (-0.25, 0.25):
        bx0, by0 = pt(sx - 0.13, -0.275)
        bx1, by1 = pt(sx + 0.13, -0.275)
        draw.rounded_rectangle([bx0, by0 - bmp_h / 2, bx1, by1 + bmp_h / 2], radius=int(bmp_h / 2), fill=PAD_STROKE)

    # Center glowing emerald power orb (original geometric ring + core dot, NOT a trademarked X)
    orb_x, orb_y = pt(0.0, -0.115)
    orb_r = 0.082 * scale
    if active_glow:
        glow_layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
        gdraw = ImageDraw.Draw(glow_layer)
        gr = orb_r * 2.4
        gdraw.ellipse([orb_x - gr, orb_y - gr, orb_x + gr, orb_y + gr], fill=(48, 232, 112, 165))
        glow_layer = glow_layer.filter(ImageFilter.GaussianBlur(radius=int(0.06 * scale)))
        layer = Image.alpha_composite(layer, glow_layer)
        draw = ImageDraw.Draw(layer)

    draw.ellipse([orb_x - orb_r, orb_y - orb_r, orb_x + orb_r, orb_y + orb_r], fill=PAD_WELL)
    ring_r = orb_r * 0.78
    draw.ellipse(
        [orb_x - ring_r, orb_y - ring_r, orb_x + ring_r, orb_y + ring_r],
        outline=EMERALD_BRIGHT if active_glow else EMERALD_CORE,
        width=max(4, int(0.022 * scale)),
    )
    dot_r = orb_r * 0.34
    draw.ellipse(
        [orb_x - dot_r, orb_y - dot_r, orb_x + dot_r, orb_y + dot_r],
        fill=WHITE if active_glow else EMERALD_BRIGHT,
    )

    # Left D-pad (crisp geometric plus inside circular well)
    dp_x, dp_y = pt(-0.24, -0.02)
    well_r = 0.115 * scale
    draw.ellipse([dp_x - well_r, dp_y - well_r, dp_x + well_r, dp_y + well_r], fill=PAD_WELL)
    arm_l = 0.082 * scale
    arm_w = 0.032 * scale
    draw.rounded_rectangle([dp_x - arm_l, dp_y - arm_w, dp_x + arm_l, dp_y + arm_w], radius=int(arm_w * 0.45), fill=WHITE)
    draw.rounded_rectangle([dp_x - arm_w, dp_y - arm_l, dp_x + arm_w, dp_y + arm_l], radius=int(arm_w * 0.45), fill=WHITE)

    # Right ABXY diamond face buttons
    ab_x, ab_y = pt(0.24, -0.03)
    ab_well = 0.125 * scale
    draw.ellipse([ab_x - ab_well, ab_y - ab_well, ab_x + ab_well, ab_y + ab_well], fill=PAD_WELL)
    off = 0.066 * scale
    br = 0.036 * scale
    buttons = [
        (0.0, off, BTN_A),     # Bottom: A (Green)
        (off, 0.0, BTN_B),     # Right: B (Red)
        (-off, 0.0, BTN_X),    # Left: X (Blue)
        (0.0, -off, BTN_Y),    # Top: Y (Amber)
    ]
    for dx, dy, col in buttons:
        bx, by = ab_x + dx, ab_y + dy
        draw.ellipse([bx - br, by - br, bx + br, by + br], fill=col)

    # Two compact pill indicators (View / Menu)
    for sx in (-0.065, 0.065):
        px, py = pt(sx, 0.02)
        pr = 0.022 * scale
        draw.ellipse([px - pr, py - pr, px + pr, py + pr], fill=PAD_STROKE)

    return Image.alpha_composite(img, layer)


def render_xbox_default() -> Image.Image:
    """Default & generic Xbox icon: obsidian squircle + original geometric controller."""
    tile = make_rounded_tile(
        MASTER_SIZE,
        BG_TOP,
        BG_BOTTOM,
        border_col=EMERALD_CORE,
        border_width=22,
        glow_center=(0.5, 0.34),
        glow_radius_ratio=0.45,
        glow_color=(24, 180, 68, 70),
    )
    return draw_controller_emblem(tile, MASTER_SIZE * 0.5, MASTER_SIZE * 0.52, MASTER_SIZE * 0.74, active_glow=False)


def render_xbox_series_x() -> Image.Image:
    """Xbox Series X icon: matte-black monolithic vertical tower with glowing emerald top vent."""
    size = MASTER_SIZE
    tile = make_rounded_tile(
        size,
        BG_TOP,
        BG_BOTTOM,
        border_col=EMERALD_CORE,
        border_width=22,
        glow_center=(0.52, 0.24),
        glow_radius_ratio=0.42,
        glow_color=(32, 200, 86, 85),
    )

    layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    draw = ImageDraw.Draw(layer)

    # Ground shadow ellipse
    shadow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    sdraw = ImageDraw.Draw(shadow)
    sdraw.ellipse([size * 0.24, size * 0.77, size * 0.76, size * 0.89], fill=(0, 0, 0, 175))
    shadow = shadow.filter(ImageFilter.GaussianBlur(radius=28))
    tile = Image.alpha_composite(tile, shadow)

    # Isometric 3/4 tower geometry
    # Top face diamond-trapezoid
    top_l = (size * 0.31, size * 0.25)
    top_t = (size * 0.52, size * 0.16)
    top_r = (size * 0.72, size * 0.24)
    top_b = (size * 0.50, size * 0.33)

    bot_l = (size * 0.31, size * 0.76)
    bot_b = (size * 0.50, size * 0.84)
    bot_r = (size * 0.72, size * 0.75)

    # Left face (darker side)
    draw.polygon([top_l, top_b, bot_b, bot_l], fill=TOWER_FRONT)
    # Right face (deep shadow side)
    draw.polygon([top_b, top_r, bot_r, bot_b], fill=TOWER_SIDE)
    # Top face (matte top deck)
    draw.polygon([top_l, top_t, top_r, top_b], fill=TOWER_TOP)

    # Crisp edge highlights
    draw.line([top_l, top_t, top_r, top_b, top_l], fill=TOWER_EDGE, width=6)
    draw.line([top_b, bot_b], fill=TOWER_EDGE, width=5)
    draw.line([top_l, bot_l, bot_b, bot_r, top_r], fill=(54, 62, 72, 255), width=5)

    # Top recessed emerald-lit vent dish
    vent_cx = size * 0.515
    vent_cy = size * 0.245
    vent_rx = size * 0.125
    vent_ry = size * 0.052

    # Subtle green glow rising from the top vent
    vglow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    vgdraw = ImageDraw.Draw(vglow)
    vgdraw.ellipse(
        [vent_cx - vent_rx * 1.4, vent_cy - vent_ry * 2.2, vent_cx + vent_rx * 1.4, vent_cy + vent_ry * 1.6],
        fill=(44, 224, 102, 125),
    )
    vglow = vglow.filter(ImageFilter.GaussianBlur(radius=34))
    tile = Image.alpha_composite(tile, vglow)

    draw.ellipse(
        [vent_cx - vent_rx, vent_cy - vent_ry, vent_cx + vent_rx, vent_cy + vent_ry],
        fill=(14, 22, 18, 255),
        outline=EMERALD_DARK,
        width=5,
    )

    # Concentric green-lit vent perforations
    for ring_i, (count, rf) in enumerate([(1, 0.0), (8, 0.44), (14, 0.78)]):
        for k in range(count):
            ang = (2.0 * math.pi * k) / max(1, count)
            px = vent_cx + math.cos(ang) * vent_rx * rf
            py = vent_cy + math.sin(ang) * vent_ry * rf
            dr = 7 if ring_i < 2 else 6
            col = EMERALD_BRIGHT if ring_i < 2 else EMERALD_CORE
            draw.ellipse([px - dr, py - dr * 0.65, px + dr, py + dr * 0.65], fill=col)

    # Power status dot near upper-left of front face
    pdot_x = size * 0.365
    pdot_y = size * 0.345
    draw.ellipse([pdot_x - 13, pdot_y - 13, pdot_x + 13, pdot_y + 13], fill=EMERALD_BRIGHT)
    draw.ellipse([pdot_x - 6, pdot_y - 6, pdot_x + 6, pdot_y + 6], fill=WHITE)

    # Subtle vertical optical disc slot on lower-left front face
    slot_x = size * 0.355
    draw.rounded_rectangle(
        [slot_x - 4, size * 0.54, slot_x + 4, size * 0.72],
        radius=4,
        fill=(10, 13, 16, 255),
    )

    return Image.alpha_composite(tile, layer)


def render_xbox_series_s() -> Image.Image:
    """Xbox Series S icon: crisp matte-white compact rectangle with bold circular acoustic grille."""
    size = MASTER_SIZE
    tile = make_rounded_tile(
        size,
        BG_SLATE_TOP,
        BG_SLATE_BOTTOM,
        border_col=EMERALD_CORE,
        border_width=22,
        glow_center=(0.5, 0.5),
        glow_radius_ratio=0.48,
        glow_color=(42, 210, 108, 65),
    )

    layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    draw = ImageDraw.Draw(layer)

    # Drop shadow
    shadow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    sdraw = ImageDraw.Draw(shadow)
    sdraw.rounded_rectangle(
        [size * 0.16, size * 0.33, size * 0.86, size * 0.76],
        radius=36,
        fill=(0, 0, 0, 165),
    )
    shadow = shadow.filter(ImageFilter.GaussianBlur(radius=30))
    tile = Image.alpha_composite(tile, shadow)

    # Main matte-white chassis (horizontal profile)
    bx0, by0 = size * 0.15, size * 0.28
    bx1, by1 = size * 0.85, size * 0.72
    draw.rounded_rectangle([bx0, by0, bx1, by1], radius=34, fill=SERIES_S_SHADE)
    draw.rounded_rectangle(
        [bx0, by0, bx1, by1 - 24],
        radius=32,
        fill=SERIES_S_BODY,
        outline=SERIES_S_EDGE,
        width=6,
    )

    # Subtle bottom dark trim shadow
    draw.rounded_rectangle(
        [bx0 + 18, by1 - 16, bx1 - 18, by1 - 4],
        radius=6,
        fill=(140, 152, 166, 255),
    )

    # Signature large circular dark acoustic vent grille on right half
    vcx = size * 0.625
    vcy = size * 0.49
    vr = size * 0.155
    draw.ellipse([vcx - vr, vcy - vr, vcx + vr, vcy + vr], fill=SERIES_S_VENT, outline=SERIES_S_VENT_RING, width=7)

    # Fine concentric dot pattern inside circular vent
    for ring_r, count in [(0.0, 1), (0.28, 7), (0.54, 13), (0.78, 19)]:
        for k in range(count):
            ang = (2.0 * math.pi * k) / max(1, count)
            px = vcx + math.cos(ang) * vr * ring_r
            py = vcy + math.sin(ang) * vr * ring_r
            dr = 6
            draw.ellipse([px - dr, py - dr, px + dr, py + dr], fill=(56, 66, 78, 255))

    # Emerald power dot on upper-left of white chassis
    pdot_x = size * 0.265
    pdot_y = size * 0.395
    draw.ellipse([pdot_x - 20, pdot_y - 20, pdot_x + 20, pdot_y + 20], fill=(22, 168, 56, 55))
    draw.ellipse([pdot_x - 12, pdot_y - 12, pdot_x + 12, pdot_y + 12], fill=EMERALD_CORE)
    draw.ellipse([pdot_x - 5, pdot_y - 5, pdot_x + 5, pdot_y + 5], fill=WHITE)

    # Minimal front pairing bar accent on lower-left
    draw.rounded_rectangle(
        [size * 0.24, size * 0.59, size * 0.34, size * 0.615],
        radius=8,
        fill=(152, 164, 178, 255),
    )

    return Image.alpha_composite(tile, layer)


def render_xbox_playing() -> Image.Image:
    """Active/Playing tab badge for proxy 5002: luminous emerald rim + glowing controller + play pill."""
    size = MASTER_SIZE
    tile = make_rounded_tile(
        size,
        (20, 42, 30, 255),
        (9, 18, 13, 255),
        border_col=EMERALD_BRIGHT,
        border_width=28,
        glow_center=(0.5, 0.45),
        glow_radius_ratio=0.58,
        glow_color=(46, 232, 114, 120),
    )
    tile = draw_controller_emblem(tile, size * 0.48, size * 0.55, size * 0.70, active_glow=True)

    # Top-right glowing green "Playing" badge circle with crisp white play triangle
    badge = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    bdraw = ImageDraw.Draw(badge)
    bcx, bcy = size * 0.76, size * 0.24
    br = size * 0.145

    # Halo behind badge
    halo = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    hdraw = ImageDraw.Draw(halo)
    hdraw.ellipse([bcx - br * 1.35, bcy - br * 1.35, bcx + br * 1.35, bcy + br * 1.35], fill=(48, 235, 115, 130))
    halo = halo.filter(ImageFilter.GaussianBlur(radius=24))
    tile = Image.alpha_composite(tile, halo)

    bdraw.ellipse([bcx - br, bcy - br, bcx + br, bcy + br], fill=EMERALD_CORE, outline=WHITE, width=10)
    tri = [
        (bcx - br * 0.28, bcy - br * 0.42),
        (bcx - br * 0.28, bcy + br * 0.42),
        (bcx + br * 0.46, bcy),
    ]
    bdraw.polygon(tri, fill=WHITE)
    return Image.alpha_composite(tile, badge)


def render_composer_device_icon(target_size: int) -> Image.Image:
    """High-contrast simplified icon tailored for 16x16 and 32x32 Composer Pro GIFs."""
    # Render at 8x oversampling for razor-sharp small-icon edges
    ss = target_size * 8
    img = Image.new("RGBA", (ss, ss), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)

    pad = int(ss * 0.06)
    rad = int(ss * 0.22)
    border = max(6, int(ss * 0.09))

    # Dark rounded tile with vivid emerald rim
    draw.rounded_rectangle([pad, pad, ss - pad, ss - pad], radius=rad, fill=(18, 23, 28, 255), outline=EMERALD_BRIGHT, width=border)

    # Bold simplified geometric controller body for tiny legibility
    cx, cy = ss * 0.5, ss * 0.52
    r_lobe = ss * 0.18
    for sx in (-0.21, 0.21):
        lx = cx + sx * ss
        ly = cy - 0.04 * ss
        draw.ellipse([lx - r_lobe, ly - r_lobe, lx + r_lobe, ly + r_lobe], fill=(64, 76, 90, 255))
    draw.rounded_rectangle(
        [cx - ss * 0.24, cy - ss * 0.20, cx + ss * 0.24, cy + ss * 0.14],
        radius=int(ss * 0.08),
        fill=(64, 76, 90, 255),
    )
    # Grip nubs
    r_grip = ss * 0.105
    for sx in (-0.26, 0.26):
        gx = cx + sx * ss
        gy = cy + 0.14 * ss
        draw.ellipse([gx - r_grip, gy - r_grip, gx + r_grip, gy + r_grip], fill=(64, 76, 90, 255))

    # Vivid emerald center dot + subtle D-pad & button highlights
    orb_r = ss * 0.115
    draw.ellipse([cx - orb_r, cy - ss * 0.05 - orb_r, cx + orb_r, cy - ss * 0.05 + orb_r], fill=EMERALD_BRIGHT)
    if target_size >= 32:
        # Left white D-pad dot, right green/red/blue/amber accent dots
        dpx = cx - ss * 0.22
        dpy = cy - ss * 0.01
        dr = ss * 0.045
        draw.rectangle([dpx - dr * 1.4, dpy - dr * 0.55, dpx + dr * 1.4, dpy + dr * 0.55], fill=WHITE)
        draw.rectangle([dpx - dr * 0.55, dpy - dr * 1.4, dpx + dr * 0.55, dpy + dr * 1.4], fill=WHITE)

        abx = cx + ss * 0.22
        aby = cy - ss * 0.01
        br = ss * 0.042
        bo = ss * 0.065
        draw.ellipse([abx - br, aby + bo - br, abx + br, aby + bo + br], fill=BTN_A)
        draw.ellipse([abx + bo - br, aby - br, abx + bo + br, aby + br], fill=BTN_B)
        draw.ellipse([abx - bo - br, aby - br, abx - bo + br, aby + br], fill=BTN_X)
        draw.ellipse([abx - br, aby - bo - br, abx + br, aby - bo + br], fill=BTN_Y)

    return img.resize((target_size, target_size), Image.Resampling.LANCZOS)


def save_transparent_gif(rgba_img: Image.Image, dest: Path) -> None:
    """Convert an RGBA image to a crisp palette GIF preserving transparency."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    alpha = rgba_img.getchannel("A")
    # Quantize RGB portion into 255 colors, reserve index 255 for transparent pixels
    rgb = rgba_img.convert("RGB")
    paletted = rgb.quantize(colors=255, method=Image.Quantize.MEDIANCUT, dither=Image.Dither.NONE)
    # Threshold alpha cleanly for transparent corners
    mask = alpha.point(lambda a: 255 if a < 128 else 0)
    paletted.paste(255, mask)
    paletted.save(dest, format="GIF", transparency=255, disposal=2, optimize=True)


def save_png(rgba_img: Image.Image, size: int, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    resized = rgba_img.resize((size, size), Image.Resampling.LANCZOS)
    resized.save(dest, format="PNG", optimize=True)


def generate_all(icons_dir: Path) -> None:
    masters: Dict[str, Image.Image] = {
        "xbox": render_xbox_default(),
        "xbox_series_x": render_xbox_series_x(),
        "xbox_series_s": render_xbox_series_s(),
    }
    playing_master = render_xbox_playing()

    for dim in (70, 90, 300):
        for name, master in masters.items():
            save_png(master, dim, icons_dir / f"{dim}x{dim}" / f"{name}.png")
        save_png(playing_master, dim, icons_dir / "tabs" / f"{dim}x{dim}" / "xbox_playing.png")

    save_transparent_gif(render_composer_device_icon(16), icons_dir / "device_sm.gif")
    save_transparent_gif(render_composer_device_icon(32), icons_dir / "device_lg.gif")


def verify_all(icons_dir: Path) -> Tuple[bool, List[str]]:
    errors: List[str] = []
    report: List[str] = []
    for rel_path, expected_fmt, expected_size in EXPECTED_SPECS:
        full_path = icons_dir / rel_path
        if not full_path.is_file():
            errors.append(f"MISSING: {full_path}")
            continue
        try:
            with Image.open(full_path) as im:
                fmt = im.format
                dims = im.size
                if fmt != expected_fmt:
                    errors.append(f"FORMAT MISMATCH {rel_path}: got {fmt}, expected {expected_fmt}")
                if dims != expected_size:
                    errors.append(f"SIZE MISMATCH {rel_path}: got {dims}, expected {expected_size}")
                report.append(f"OK {rel_path} ({fmt}, {dims[0]}x{dims[1]}, {full_path.stat().st_size} bytes)")
        except Exception as exc:
            errors.append(f"OPEN ERROR {rel_path}: {exc}")
    return (len(errors) == 0, report + errors)


def main() -> int:
    repo_root = Path(__file__).resolve().parent.parent
    default_icons = repo_root / "src" / "xbox_driver" / "www" / "icons"

    parser = argparse.ArgumentParser(description="Generate clean-room Control4 xbox_driver icons.")
    parser.add_argument("--icons-dir", type=Path, default=default_icons, help="Target icons directory")
    parser.add_argument("--verify-only", action="store_true", help="Only verify existing icons")
    args = parser.parse_args()

    if not args.verify_only:
        generate_all(args.icons_dir)

    ok, lines = verify_all(args.icons_dir)
    for line in lines:
        print(line)

    if not ok:
        print("Icon verification FAILED.", file=sys.stderr)
        return 1

    print(f"Verified all {len(EXPECTED_SPECS)} clean-room icons in {args.icons_dir}.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
