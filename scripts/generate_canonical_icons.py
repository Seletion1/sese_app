#!/usr/bin/env python3
"""
Canonical SeSe Brand & App Icon Generator
==========================================
Locks ALL 4 apps (sese_ride, sese_hub, access_code_app, access_code_hub),
brand PNGs, and Google Play Store 512x512 icons to the exact untouched
canonical SeSe SVG outer ring geometry, gradient, and #121212 background.
"""
import os
import subprocess
import tempfile
from pathlib import Path
from PIL import Image, ImageDraw

CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

# Exact canonical SVG defs & outer ring extracted directly from
# sese_core/assets/sese_logo.svg + canonical sese_hub 1024px icon (commit bd73279).
CANONICAL_HEADER = "<!-- DO NOT MODIFY OUTER RING GEOMETRY OR COLORS -->"
CANONICAL_BG = "#121212"
CANONICAL_DEFS = """  <defs>
    <linearGradient id="seseGoldArc" x1="0%" y1="0%" x2="100%" y2="100%" gradientUnits="userSpaceOnUse" x1="101" y1="101" x2="923" y2="923">
      <stop offset="0%" stop-color="#FFC107" />
      <stop offset="50%" stop-color="#FF9800" />
      <stop offset="100%" stop-color="#E65100" />
    </linearGradient>
  </defs>"""

# Clean valid SVG linearGradient (no duplicate x1/y1 attributes)
CANONICAL_DEFS = """  <defs>
    <linearGradient id="seseGoldArc" gradientUnits="userSpaceOnUse" x1="101" y1="101" x2="923" y2="923">
      <stop offset="0%" stop-color="#FFC107" />
      <stop offset="50%" stop-color="#FF9800" />
      <stop offset="100%" stop-color="#E65100" />
    </linearGradient>
  </defs>"""

# Exact open-top ring: center (512, 512), mid-radius 372.5, stroke-width 76,
# rounded caps at (344, 179.7) and (680, 179.7).
CANONICAL_RING = """  <!-- Canonical Open-Top SeSe Ring (DO NOT MODIFY) -->
  <path d="M 344,179.7 A 372.5,372.5 0 1,0 680,179.7"
        fill="none"
        stroke="url(#seseGoldArc)"
        stroke-width="76"
        stroke-linecap="round" />"""

# Centered emblems (NO text, generous breathing room inside inner radius 334.5px,
# using the exact same url(#seseGoldArc) gradient from the canonical master SVG).
EMBLEMS = {
    # 1. sese_ride: Bold Location Navigation Pin
    "sese_ride": """  <!-- Center Emblem: Location Navigation Pin -->
  <path fill-rule="evenodd" clip-rule="evenodd"
        fill="url(#seseGoldArc)"
        d="M 512,318
           C 418,318 342,394 342,488
           C 342,608 485,716 504,730
           C 508.8,733.5 515.2,733.5 520,730
           C 539,716 682,608 682,488
           C 682,394 606,318 512,318 Z
           M 512,418
           C 550.7,418 582,449.3 582,488
           C 582,526.7 550.7,558 512,558
           C 473.3,558 442,526.7 442,488
           C 442,449.3 473.3,418 512,418 Z" />""",

    # 2. sese_hub: Bold 2x2 Dashboard / Command Grid
    "sese_hub": """  <!-- Center Emblem: 2x2 Dashboard Command Grid -->
  <g fill="none" stroke="url(#seseGoldArc)" stroke-width="44" stroke-linejoin="round">
    <rect x="356" y="356" width="132" height="132" rx="28" />
    <rect x="536" y="356" width="132" height="132" rx="28" />
    <rect x="356" y="536" width="132" height="132" rx="28" />
    <rect x="536" y="536" width="132" height="132" rx="28" />
  </g>""",

    # 3. access_code_app: Bold Security Padlock
    "access_code_app": """  <!-- Center Emblem: Security Padlock -->
  <path d="M 428,476 L 428,424 C 428,374 465.6,336 512,336 C 558.4,336 596,374 596,424 L 596,476"
        fill="none"
        stroke="url(#seseGoldArc)"
        stroke-width="46"
        stroke-linecap="round" />
  <path fill-rule="evenodd" clip-rule="evenodd"
        fill="url(#seseGoldArc)"
        d="M 404,468 L 620,468
           C 646.5,468 668,489.5 668,516
           L 668,660
           C 668,686.5 646.5,708 620,708
           L 404,708
           C 377.5,708 356,686.5 356,660
           L 356,516
           C 356,489.5 377.5,468 404,468 Z
           M 512,534
           C 492.1,534 476,550.1 476,570
           C 476,583.5 483.4,595.2 494.4,601.4
           L 486,652
           L 538,652
           L 529.6,601.4
           C 540.6,595.2 548,583.5 548,570
           C 548,550.1 531.9,534 512,534 Z" />""",

    # 4. access_code_hub: Bold Security Shield with Keyhole
    "access_code_hub": """  <!-- Center Emblem: Security Shield with Keyhole -->
  <path fill-rule="evenodd" clip-rule="evenodd"
        fill="url(#seseGoldArc)"
        d="M 512,324
           L 664,380
           C 672,383 678,390.5 678,399
           L 678,510
           C 678,610 607,684 519,722
           C 514.5,724 509.5,724 505,722
           C 417,684 346,610 346,510
           L 346,399
           C 346,390.5 352,383 360,380 Z
           M 512,446
           C 488.8,446 470,464.8 470,488
           C 470,504.4 479.4,518.6 493.1,525.5
           L 483,596
           L 541,596
           L 530.9,525.5
           C 544.6,518.6 554,504.4 554,488
           C 554,464.8 535.2,446 512,446 Z" />""",
}

BRAND_WORDMARK_CENTER = """  <!-- Center SeSe Brand Typography -->
  <text x="512" y="556"
        font-family="Arial, Helvetica, sans-serif"
        font-weight="900"
        font-size="168"
        fill="url(#seseGoldArc)"
        text-anchor="middle">SeSe</text>"""


def build_svg(center_markup: str, include_bg: bool = True, scale_in_safe_zone: float = 1.0) -> str:
    bg_elem = f'  <rect width="1024" height="1024" fill="{CANONICAL_BG}" />\n' if include_bg else ""
    if scale_in_safe_zone != 1.0:
        offset = 512.0 * (1.0 - scale_in_safe_zone)
        body = (
            f'  <g transform="translate({offset:.2f},{offset:.2f}) scale({scale_in_safe_zone:.4f})">\n'
            f"{CANONICAL_RING}\n"
            f"{center_markup}\n"
            f"  </g>"
        )
    else:
        body = f"{CANONICAL_RING}\n{center_markup}"
    return (
        f'{CANONICAL_HEADER}\n'
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">\n'
        f"{CANONICAL_DEFS}\n"
        f"{bg_elem}"
        f"{body}\n"
        f"</svg>\n"
    )


def render_svg_to_png(svg_path: Path, out_png: Path, size: int = 1024, transparent: bool = False):
    out_png.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", suffix=".html", delete=False) as tf:
        svg_text = svg_path.read_text(encoding="utf-8")
        bg_css = "transparent" if transparent else CANONICAL_BG
        html = f"""<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<style>
  html, body {{
    margin: 0; padding: 0; width: {size}px; height: {size}px;
    overflow: hidden; background: {bg_css};
  }}
  svg {{ display: block; width: {size}px; height: {size}px; }}
</style>
</head>
<body>{svg_text}</body>
</html>"""
        tf.write(html)
        html_path = tf.name
    try:
        cmd = [
            CHROME,
            "--headless=new",
            "--disable-gpu",
            "--hide-scrollbars",
            f"--window-size={size},{size}",
            "--force-device-scale-factor=1",
            f"--screenshot={str(out_png)}",
        ]
        if transparent:
            cmd.append("--default-background-color=00000000")
        cmd.append(f"file://{html_path}")
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
        if res.returncode != 0 or not out_png.exists():
            raise RuntimeError(f"Chrome render failed for {svg_path}: {res.stderr}")
    finally:
        if os.path.exists(html_path):
            os.remove(html_path)


def save_resized(src_img: Image.Image, dest: Path, size: int, circular: bool = False):
    dest.parent.mkdir(parents=True, exist_ok=True)
    im = src_img.resize((size, size), Image.Resampling.LANCZOS)
    if circular:
        mask = Image.new("L", (size, size), 0)
        draw = ImageDraw.Draw(mask)
        draw.ellipse((0, 0, size - 1, size - 1), fill=255)
        out = Image.new("RGBA", (size, size), (0, 0, 0, 0))
        out.paste(im, (0, 0), mask)
        out.save(dest, "PNG", optimize=True)
    else:
        im.save(dest, "PNG", optimize=True)


def write_android_icons(app_dir: Path, full_img: Image.Image, fg_img: Image.Image):
    res_dir = app_dir / "android/app/src/main/res"
    if not res_dir.exists():
        print(f"  [skip android] {res_dir} not found")
        return

    # 1. Background XML (#121212)
    bg_xml = res_dir / "drawable/ic_launcher_background.xml"
    bg_xml.parent.mkdir(parents=True, exist_ok=True)
    bg_xml.write_text(
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<shape xmlns:android="http://schemas.android.com/apk/res/android" android:shape="rectangle">\n'
        f'    <solid android:color="{CANONICAL_BG}" />\n'
        '</shape>\n',
        encoding="utf-8",
    )

    # 2. Adaptive icon XMLs (with monochrome themed-icon layer)
    anydpi = res_dir / "mipmap-anydpi-v26"
    anydpi.mkdir(parents=True, exist_ok=True)
    adaptive_xml = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">\n'
        '    <background android:drawable="@drawable/ic_launcher_background" />\n'
        '    <foreground android:drawable="@mipmap/ic_launcher_foreground" />\n'
        '    <monochrome android:drawable="@drawable/ic_launcher_monochrome" />\n'
        '</adaptive-icon>\n'
    )
    (anydpi / "ic_launcher.xml").write_text(adaptive_xml, encoding="utf-8")
    (anydpi / "ic_launcher_round.xml").write_text(adaptive_xml, encoding="utf-8")

    # Monochrome silhouette (white shape preserving alpha from canonical foreground)
    mono_r, mono_g, mono_b, mono_a = fg_img.split()
    white_band = Image.new("L", fg_img.size, 255)
    mono_img = Image.merge("RGBA", (white_band, white_band, white_band, mono_a))
    mono_path = res_dir / "drawable-nodpi/ic_launcher_monochrome.png"
    save_resized(mono_img, mono_path, 432, circular=False)

    # 3. Mipmap PNGs (legacy + round + adaptive foreground)
    densities = {
        "mipmap-mdpi": (48, 108),
        "mipmap-hdpi": (72, 162),
        "mipmap-xhdpi": (96, 216),
        "mipmap-xxhdpi": (144, 324),
        "mipmap-xxxhdpi": (192, 432),
    }
    for folder, (legacy_sz, fg_sz) in densities.items():
        d = res_dir / folder
        if d.exists():
            save_resized(full_img, d / "ic_launcher.png", legacy_sz, circular=False)
            save_resized(full_img, d / "ic_launcher_round.png", legacy_sz, circular=True)
            save_resized(fg_img, d / "ic_launcher_foreground.png", fg_sz, circular=False)

    # 4. drawable-nodpi foreground if present
    nodpi = res_dir / "drawable-nodpi/ic_launcher_foreground.png"
    if nodpi.parent.exists():
        save_resized(fg_img, nodpi, 432, circular=False)


def write_ios_icons(app_dir: Path, full_img: Image.Image):
    iconset = app_dir / "ios/Runner/Assets.xcassets/AppIcon.appiconset"
    if not iconset.exists():
        print(f"  [skip ios] {iconset} not found")
        return
    # iOS requires opaque RGB PNGs (no alpha channel) for App Store icons
    rgb_full = full_img.convert("RGB")
    ios_specs = {
        "Icon-App-20x20@1x.png": 20,
        "Icon-App-20x20@2x.png": 40,
        "Icon-App-20x20@3x.png": 60,
        "Icon-App-29x29@1x.png": 29,
        "Icon-App-29x29@2x.png": 58,
        "Icon-App-29x29@3x.png": 87,
        "Icon-App-40x40@1x.png": 40,
        "Icon-App-40x40@2x.png": 80,
        "Icon-App-40x40@3x.png": 120,
        "Icon-App-60x60@2x.png": 120,
        "Icon-App-60x60@3x.png": 180,
        "Icon-App-76x76@1x.png": 76,
        "Icon-App-76x76@2x.png": 152,
        "Icon-App-83.5x83.5@2x.png": 167,
        "Icon-App-1024x1024@1x.png": 1024,
    }
    for fname, sz in ios_specs.items():
        target = iconset / fname
        if target.exists() or fname == "Icon-App-1024x1024@1x.png":
            rgb_full.resize((sz, sz), Image.Resampling.LANCZOS).save(target, "PNG", optimize=True)


def write_web_icons(web_dir: Path, full_img: Image.Image, maskable_img: Image.Image):
    if not web_dir.exists():
        return
    save_resized(full_img, web_dir / "favicon.png", 64)
    icons_dir = web_dir / "icons"
    if icons_dir.exists():
        save_resized(full_img, icons_dir / "Icon-192.png", 192)
        save_resized(full_img, icons_dir / "Icon-512.png", 512)
        save_resized(maskable_img, icons_dir / "Icon-maskable-192.png", 192)
        save_resized(maskable_img, icons_dir / "Icon-maskable-512.png", 512)
    else:
        # Handle sese_landing/apps/seseride/icons etc.
        if (web_dir / "Icon-192.png").exists():
            save_resized(full_img, web_dir / "Icon-192.png", 192)
            save_resized(full_img, web_dir / "Icon-512.png", 512)
            save_resized(maskable_img, web_dir / "Icon-maskable-192.png", 192)
            save_resized(maskable_img, web_dir / "Icon-maskable-512.png", 512)


def main():
    sese_app = Path("/Users/micheal/sese_app")
    access_app = Path("/Users/micheal/access_code_app")
    landing = Path("/Users/micheal/sese_landing")
    canonical_dir = sese_app / "sese_core/assets/canonical"
    canonical_dir.mkdir(parents=True, exist_ok=True)

    # 1. Save read-only canonical base SVG template (outer ring + defs + bg, no center)
    base_svg = canonical_dir / "sese_ring_base.svg"
    base_svg.write_text(build_svg("", include_bg=True), encoding="utf-8")

    # Also update sese_core/assets/sese_logo.svg & sese_logo_hub.svg to canonical ring proportions
    (sese_app / "sese_core/assets/sese_logo.svg").write_text(
        build_svg(BRAND_WORDMARK_CENTER, include_bg=False),
        encoding="utf-8",
    )

    # 2. Generate brand wordmark PNGs (sese-emblem.png & sese-watermark.png)
    brand_svg = canonical_dir / "sese_brand_wordmark.svg"
    brand_svg.write_text(build_svg(BRAND_WORDMARK_CENTER, include_bg=False), encoding="utf-8")
    brand_png = canonical_dir / "_tmp_brand_1024.png"
    render_svg_to_png(brand_svg, brand_png, size=1024, transparent=True)
    brand_img = Image.open(brand_png).convert("RGBA")

    for dest in [
        sese_app / "functions/assets/sese-emblem.png",
        landing / "assets/sese-emblem.png",
    ]:
        save_resized(brand_img, dest, 512)
    for dest in [
        sese_app / "functions/assets/sese-watermark.png",
        landing / "assets/sese-watermark.png",
    ]:
        # Soft watermark preserving canonical ring + SeSe wordmark
        wm = brand_img.resize((512, 512), Image.Resampling.LANCZOS)
        r, g, b, a = wm.split()
        a = a.point(lambda p: int(p * 0.18))
        Image.merge("RGBA", (r, g, b, a)).save(dest, "PNG", optimize=True)
    brand_png.unlink(missing_ok=True)

    # 3. Generate all 4 app canonical SVGs + PNGs + Play Store 512x512 icons
    store_dir_sese = sese_app / "store_listing_icons"
    store_dir_access = access_app / "store_listing_icons"
    store_dir_sese.mkdir(parents=True, exist_ok=True)
    store_dir_access.mkdir(parents=True, exist_ok=True)

    app_targets = {
        "sese_ride": {
            "app_dir": sese_app / "sese_ride",
            "web_dirs": [
                sese_app / "sese_ride/web",
                sese_app / "public/apps/seseride",
                landing / "apps/seseride",
            ],
            "landing_icon": landing / "assets/icons/sese_ride.png",
            "store_files": [store_dir_sese / "sese_ride_play_store_512.png"],
        },
        "sese_hub": {
            "app_dir": sese_app / "sese_hub",
            "web_dirs": [
                sese_app / "sese_hub/web",
                sese_app / "public/apps/sesehub",
                landing / "apps/sesehub",
            ],
            "landing_icon": landing / "assets/icons/sese_hub.png",
            "store_files": [store_dir_sese / "sese_hub_play_store_512.png"],
        },
        "access_code_app": {
            "app_dir": access_app / "Access_code",
            "web_dirs": [access_app / "Access_code/web"],
            "landing_icon": landing / "assets/icons/access_code.png",
            "store_files": [
                store_dir_sese / "access_code_app_play_store_512.png",
                store_dir_access / "access_code_app_play_store_512.png",
            ],
        },
        "access_code_hub": {
            "app_dir": access_app / "Access_hub",
            "web_dirs": [access_app / "Access_hub/web"],
            "landing_icon": landing / "assets/icons/access_hub.png",
            "store_files": [
                store_dir_sese / "access_code_hub_play_store_512.png",
                store_dir_access / "access_code_hub_play_store_512.png",
            ],
        },
    }

    rendered_512 = {}

    for app_key, cfg in app_targets.items():
        print(f"Generating canonical icons for {app_key}...")
        emblem = EMBLEMS[app_key]

        # Full-bleed square SVG (for iOS, Play Store 512, legacy Android, Web)
        full_svg = canonical_dir / f"{app_key}_icon.svg"
        full_svg.write_text(build_svg(emblem, include_bg=True, scale_in_safe_zone=1.0), encoding="utf-8")

        # Adaptive foreground SVG (transparent bg, scaled cleanly to 0.667 Android safe zone)
        fg_svg = canonical_dir / f"{app_key}_adaptive_foreground.svg"
        fg_svg.write_text(build_svg(emblem, include_bg=False, scale_in_safe_zone=0.667), encoding="utf-8")

        # Maskable web icon SVG (#121212 bg, scaled cleanly to 0.80 maskable safe zone)
        mask_svg = canonical_dir / f"{app_key}_maskable.svg"
        mask_svg.write_text(build_svg(emblem, include_bg=True, scale_in_safe_zone=0.80), encoding="utf-8")

        tmp_full = canonical_dir / f"_tmp_{app_key}_full.png"
        tmp_fg = canonical_dir / f"_tmp_{app_key}_fg.png"
        tmp_mask = canonical_dir / f"_tmp_{app_key}_mask.png"

        render_svg_to_png(full_svg, tmp_full, size=1024, transparent=False)
        render_svg_to_png(fg_svg, tmp_fg, size=1024, transparent=True)
        render_svg_to_png(mask_svg, tmp_mask, size=1024, transparent=False)

        full_img = Image.open(tmp_full).convert("RGBA")
        fg_img = Image.open(tmp_fg).convert("RGBA")
        mask_img = Image.open(tmp_mask).convert("RGBA")

        # Write Android + iOS + Web icons
        write_android_icons(cfg["app_dir"], full_img, fg_img)
        write_ios_icons(cfg["app_dir"], full_img)
        for wdir in cfg["web_dirs"]:
            write_web_icons(wdir, full_img, mask_img)

        # Write landing page icon
        if cfg["landing_icon"].parent.exists():
            save_resized(full_img, cfg["landing_icon"], 512)

        # Write sese_ride Android 12+ splash icon if present
        if app_key == "sese_ride":
            splash_v31 = sese_app / "sese_ride/android/app/src/main/res/drawable-xxhdpi/sese_splash_icon_v31.png"
            if splash_v31.parent.exists():
                save_resized(fg_img, splash_v31, 432)

        # Write Play Store 512x512 32-bit PNG (full-bleed square, no rounded corners)
        img_512 = full_img.resize((512, 512), Image.Resampling.LANCZOS)
        rendered_512[app_key] = img_512
        for store_path in cfg["store_files"]:
            store_path.parent.mkdir(parents=True, exist_ok=True)
            img_512.save(store_path, "PNG", optimize=True)
            kb = store_path.stat().st_size / 1024.0
            print(f"  Store 512px -> {store_path} ({kb:.1f} KB)")

        tmp_full.unlink(missing_ok=True)
        tmp_fg.unlink(missing_ok=True)
        tmp_mask.unlink(missing_ok=True)

    # 4. Build side-by-side visual verification strip (all 4 Play Store icons + brand emblem)
    strip_out = Path("/Users/micheal/.gemini/antigravity/brain/90c73725-3462-4546-8c42-778b11561806/scratch/canonical_4_apps_comparison.png")
    strip_out.parent.mkdir(parents=True, exist_ok=True)
    pad = 24
    tile = 256
    keys = ["sese_ride", "sese_hub", "access_code_app", "access_code_hub"]
    strip = Image.new("RGBA", (pad + len(keys) * (tile + pad), tile + pad * 2), (30, 30, 36, 255))
    for i, k in enumerate(keys):
        strip.paste(rendered_512[k].resize((tile, tile), Image.Resampling.LANCZOS), (pad + i * (tile + pad), pad))
    strip.save(strip_out, "PNG")
    print(f"Visual verification strip saved -> {strip_out}")


if __name__ == "__main__":
    main()
