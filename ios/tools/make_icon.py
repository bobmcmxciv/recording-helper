"""Draws the 1024 px app icon: red rounded field, white waveform bars and a check mark."""
from PIL import Image, ImageDraw
import sys

S = 1024
img = Image.new("RGB", (S, S), (229, 71, 63))
d = ImageDraw.Draw(img)
# Soft vertical gradient.
for y in range(S):
    t = y / S
    d.line([(0, y), (S, y)], fill=(int(236 - 30 * t), int(86 - 30 * t), int(70 - 20 * t)))
bars = [0.28, 0.5, 0.78, 0.5, 0.36]
w, gap = 84, 46
x0 = (S - (len(bars) * w + (len(bars) - 1) * gap)) // 2
cy = 470
for i, h in enumerate(bars):
    x = x0 + i * (w + gap)
    hh = int(h * 520)
    d.rounded_rectangle([x, cy - hh // 2, x + w, cy + hh // 2], radius=w // 2, fill="white")
d.line([(352, 820), (462, 920), (690, 712)], fill="white", width=70, joint="curve")
for p in [(352, 820), (462, 920), (690, 712)]:
    d.ellipse([p[0] - 35, p[1] - 35, p[0] + 35, p[1] + 35], fill="white")
img.save(sys.argv[1])
