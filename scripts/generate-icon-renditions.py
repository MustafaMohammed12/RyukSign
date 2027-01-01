#!/usr/bin/env python3
"""Give every .appiconset real home-screen-size renditions.

Root cause of the recurring alternate-icon refusal
(NSPOSIXErrorDomain 35 from LSIconAlertManager, still present
in v6.26): every appiconset was single-size 1024 only, so
Assets.car carried no 60pt rendition for LaunchServices to
apply on the Home screen. Declaring loose @2x/@3x PNGs via
CFBundleIconFiles (the v6.26 attempt) did not fix it — on
current iOS the asset-catalog name is the resolution path,
and it needs device-size renditions in the catalog.

This runs before xcodebuild (Makefile + simulator workflow):
for each .appiconset it generates 120/180 (iPhone 60pt
@2x/@3x), 152 (iPad 76pt @2x) and 167 (iPad Pro 83.5pt @2x)
PNGs from the 1024 source and rewrites Contents.json with
the classic idiom slots plus the 1024 marketing slot.
Icon Composer .icon bundles (Feather, RyukSign variants)
already carry layered renditions and are untouched.

Usage: generate-icon-renditions.py [repo-root]
"""
import glob
import json
import os
import subprocess
import sys

SLOTS = [
    # (idiom, size, scale, pixel side, filename suffix)
    ("iphone", "60x60", "2x", 120, "60@2x"),
    ("iphone", "60x60", "3x", 180, "60@3x"),
    ("ipad", "76x76", "2x", 152, "76@2x"),
    ("ipad", "83.5x83.5", "2x", 167, "83.5@2x"),
]


def resize(source, destination, side):
    try:
        from PIL import Image
        with Image.open(source) as image:
            image.convert("RGB").resize(
                (side, side), Image.LANCZOS).save(destination)
        return
    except ImportError:
        pass
    # macOS CI has sips even when Pillow is absent.
    subprocess.run(
        ["sips", "-z", str(side), str(side), source,
         "--out", destination],
        check=True, capture_output=True)


def main():
    repo = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(
        os.path.dirname(os.path.abspath(__file__)))
    catalog = os.path.join(
        repo, "RyukSign", "Resources", "Assets.xcassets")
    sets = sorted(glob.glob(os.path.join(catalog, "*.appiconset")))
    if not sets:
        print(f"error: no .appiconset under {catalog}",
              file=sys.stderr)
        return 1
    for iconset in sets:
        name = os.path.basename(iconset)[:-len(".appiconset")]
        source = os.path.join(iconset, f"{name}-1024.png")
        if not os.path.isfile(source):
            print(f"error: {source} missing", file=sys.stderr)
            return 1
        images = []
        for idiom, size, scale, side, suffix in SLOTS:
            filename = f"{name}-{suffix}.png"
            resize(source, os.path.join(iconset, filename), side)
            images.append({
                "filename": filename,
                "idiom": idiom,
                "scale": scale,
                "size": size,
            })
        images.append({
            "filename": f"{name}-1024.png",
            "idiom": "ios-marketing",
            "scale": "1x",
            "size": "1024x1024",
        })
        contents = {
            "images": images,
            "info": {"author": "xcode", "version": 1},
        }
        with open(os.path.join(iconset, "Contents.json"),
                  "w", encoding="utf-8") as fh:
            json.dump(contents, fh, indent=2)
            fh.write("\n")
    print(f"Icon renditions generated for {len(sets)} appiconsets "
          "(60@2x/@3x, 76@2x, 83.5@2x, 1024 marketing)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
