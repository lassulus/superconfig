# Renders an rtl_power CSV as a PNG heatmap: frequency from left to right
# (one pixel per bin), one band of rows per integration interval.
# usage: sdr-sweep-render <in.csv> <out.png> <title>
import sys

import numpy as np
from PIL import Image, ImageDraw, ImageFont

csv_path, png_path, title = sys.argv[1:4]
ROW = 12
HEADER = 48
TICK_MHZ = 50

hops = []
for line in open(csv_path):
    f = [x.strip() for x in line.split(",")]
    hops.append((f[0] + " " + f[1], float(f[2]), float(f[4]),
                 np.array(f[6:], dtype=float)))

step = hops[0][2]
fmin = min(h[1] for h in hops)
fmax = max(h[1] + len(h[3]) * h[2] for h in hops)
times = list(dict.fromkeys(h[0] for h in hops))
grid = np.full((len(times), int(round((fmax - fmin) / step))), np.nan)
for t, low, _, db in hops:
    col = int(round((low - fmin) / step))
    n = min(len(db), grid.shape[1] - col)
    grid[times.index(t), col:col + n] = db[:n]

finite = grid[np.isfinite(grid)]
lo, hi = np.percentile(finite, [2, 99.8])
v = np.nan_to_num(np.clip((grid - lo) / (hi - lo), 0, 1))
stops = [0, 0.35, 0.7, 1]
colors = [(0, 0, 0), (40, 0, 160), (230, 40, 0), (255, 255, 120)]
rgb = np.stack(
    [np.interp(v, stops, [c[i] for c in colors]) for i in range(3)], axis=-1
).astype(np.uint8)

width = grid.shape[1]
img = Image.new("RGB", (width, HEADER + len(times) * ROW), "white")
img.paste(Image.fromarray(np.repeat(rgb, ROW, axis=0)), (0, HEADER))
draw = ImageDraw.Draw(img)
font = ImageFont.load_default(size=14)
draw.text((4, 2), "{}   {:.0f}-{:.0f} MHz, {:.1f} kHz bins, "
          "{} intervals, colour {:.1f} to {:.1f} dB".format(
              title, fmin / 1e6, fmax / 1e6, step / 1e3, len(times), lo, hi),
          fill="black", font=font)
mhz = int(np.ceil(fmin / 1e6 / TICK_MHZ)) * TICK_MHZ
while mhz * 1e6 < fmax:
    x = (mhz * 1e6 - fmin) / step
    draw.line([(x, HEADER - 10), (x, HEADER - 1)], fill="black")
    draw.text((x + 2, HEADER - 26), str(mhz), fill="black", font=font)
    mhz += TICK_MHZ
img.save(png_path)
