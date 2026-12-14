# Renders an rtl_power CSV as a spectrum chart: the whole range wrapped into
# strips, each showing the strongest level per frequency over all intervals
# (max hold), on a shared dB axis.
# usage: sdr-sweep-render <in.csv> <out.png> <title>
import sys

import numpy as np
from PIL import Image, ImageDraw, ImageFont

csv_path, png_path, title = sys.argv[1:4]
STRIPS = 8
WIDTH = 1600
LEFT = 56
RIGHT = 16
HEADER = 40
STRIP_H = 170
PLOT_H = 130
GRID_DB = 10
TICK_MHZ = 10
LABEL_MHZ = 20

hops = []
for line in open(csv_path):
    f = [x.strip() for x in line.split(",")]
    hops.append((float(f[2]), float(f[4]), np.array(f[6:], dtype=float)))

step = hops[0][1]
fmin = min(h[0] for h in hops)
fmax = max(h[0] + len(h[2]) * h[1] for h in hops)
spectrum = np.full(int(round((fmax - fmin) / step)), -np.inf)
for low, _, db in hops:
    col = int(round((low - fmin) / step))
    n = min(len(db), len(spectrum) - col)
    spectrum[col:col + n] = np.fmax(spectrum[col:col + n], db[:n])

finite = spectrum[np.isfinite(spectrum)]
lo = np.floor(finite.min() / GRID_DB) * GRID_DB
hi = np.ceil(finite.max() / GRID_DB) * GRID_DB

plot_w = WIDTH - LEFT - RIGHT
strip_hz = np.ceil((fmax - fmin) / STRIPS / 1e7) * 1e7
img = Image.new("RGB", (WIDTH, HEADER + STRIPS * STRIP_H), "white")
draw = ImageDraw.Draw(img)
font = ImageFont.load_default(size=14)
draw.text((LEFT, 10), "{}   {:.0f}-{:.0f} MHz, {:.1f} kHz bins, max hold".format(
    title, fmin / 1e6, fmax / 1e6, step / 1e3), fill="black", font=font)

for s in range(STRIPS):
    f0 = fmin + s * strip_hz
    if f0 >= fmax:
        break
    top = HEADER + s * STRIP_H
    bottom = top + PLOT_H
    for db in np.arange(lo, hi + 1, GRID_DB):
        y = bottom - (db - lo) / (hi - lo) * PLOT_H
        draw.line([(LEFT, y), (WIDTH - RIGHT, y)], fill=(225, 225, 225))
        draw.text((4, y - 8), "{:.0f} dB".format(db), fill="gray", font=font)
    mhz = int(np.ceil(f0 / 1e6 / TICK_MHZ)) * TICK_MHZ
    while mhz * 1e6 <= min(f0 + strip_hz, fmax):
        x = LEFT + (mhz * 1e6 - f0) / strip_hz * plot_w
        labelled = mhz % LABEL_MHZ == 0
        draw.line([(x, bottom), (x, bottom + (8 if labelled else 4))], fill="black")
        if labelled:
            draw.text((x - 12, bottom + 10), str(mhz), fill="black", font=font)
        mhz += TICK_MHZ
    # one point per pixel column: the strongest bin it covers
    points = []
    for px in range(plot_w):
        a = int((f0 + px / plot_w * strip_hz - fmin) / step)
        if a >= len(spectrum):
            break
        b = max(a + 1, int((f0 + (px + 1) / plot_w * strip_hz - fmin) / step))
        v = spectrum[a:b].max()
        if np.isfinite(v):
            points.append((LEFT + px, bottom - (v - lo) / (hi - lo) * PLOT_H))
    if len(points) > 1:
        draw.line(points, fill=(20, 60, 200), width=1)
    draw.rectangle([(LEFT, top), (WIDTH - RIGHT, bottom)], outline="gray")
img.save(png_path)
