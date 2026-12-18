#!/usr/bin/env python3
"""Generate the 1024x1024 app icon (no binary asset committed to git)."""
from pathlib import Path

from PIL import Image, ImageDraw

S = 1024
img = Image.new("RGB", (S, S), (10, 25, 47))  # deep navy
d = ImageDraw.Draw(img)

# Radar rings
for r in (420, 320, 220):
    d.ellipse([S / 2 - r, S / 2 - r, S / 2 + r, S / 2 + r],
              outline=(31, 78, 120), width=10)

# Audio waveform bars (the transcription part)
bars = [140, 260, 420, 560, 420, 260, 140]
bar_w, gap = 64, 36
total = len(bars) * bar_w + (len(bars) - 1) * gap
x = (S - total) / 2
for h in bars:
    d.rounded_rectangle([x, S / 2 - h / 2, x + bar_w, S / 2 + h / 2],
                        radius=bar_w / 2, fill=(64, 200, 255))
    x += bar_w + gap

# Small plane dot sweeping the radar
d.ellipse([S / 2 + 250, S / 2 - 330, S / 2 + 310, S / 2 - 270],
          fill=(255, 210, 63))

out = Path(__file__).resolve().parent.parent / \
    "ATCApp/Assets.xcassets/AppIcon.appiconset/icon-1024.png"
out.parent.mkdir(parents=True, exist_ok=True)
img.save(out)
print(f"wrote {out}")
