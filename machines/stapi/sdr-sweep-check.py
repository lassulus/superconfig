# Compares an rtl_power sweep with the sweeps before it and lists what is out
# of the usual: frequencies far stronger than they ever usually get (new
# signals) or far weaker than they always are (usual signals missing). Each
# sweep is kept as a max-hold level per grid bin (<sweep>.npy) for later
# comparisons; the result goes to <sweep>.json.
# usage: sdr-sweep-check [options] <sweep.csv>
import argparse
import glob
import json
import os
import warnings

import numpy as np

# bins no sweep covers (below 24 MHz) are all-NaN columns; their NaN results are fine
warnings.filterwarnings("ignore", "All-NaN slice", RuntimeWarning)

ap = argparse.ArgumentParser()
ap.add_argument("csv")
ap.add_argument("--grid", type=float, default=100e3, help="Hz per compared bin")
ap.add_argument("--history", type=int, default=56, help="earlier sweeps to compare with")
ap.add_argument("--min-history", type=int, default=16, help="report nothing with fewer earlier sweeps")
ap.add_argument("--quantile", type=float, default=0.1, help="usual range: this quantile up to 1 - it")
ap.add_argument("--margin", type=float, default=10.0, help="dB outside the usual range to report")
a = ap.parse_args()

name = os.path.splitext(a.csv)[0]

# max hold per grid bin, the grid anchored at 0 Hz so all sweeps line up
levels = np.full(1, -np.inf, dtype=np.float32)
for line in open(a.csv):
    f = line.split(",")
    low, step = float(f[2]), float(f[4])
    db = np.array(f[6:], dtype=np.float32)
    idx = ((low + (np.arange(len(db)) + 0.5) * step) / a.grid).astype(int)
    if idx[-1] >= len(levels):
        levels = np.concatenate([levels, np.full(idx[-1] + 1 - len(levels), -np.inf, dtype=np.float32)])
    np.maximum.at(levels, idx, db)
levels[np.isinf(levels)] = np.nan

earlier = sorted(p for p in glob.glob("*Z.npy") if p < name + ".npy")[-a.history:]
np.save(name + ".npy", levels)

result = {"time": name, "csv": a.csv, "history": len(earlier), "anomalies": []}
if len(earlier) >= a.min_history:
    hist = [np.load(p) for p in earlier]
    width = max(len(levels), *(len(h) for h in hist))
    hist = np.stack([np.pad(h, (0, width - len(h)), constant_values=np.nan) for h in hist])
    cur = np.pad(levels, (0, width - len(levels)), constant_values=np.nan)
    # the automatic gain shifts whole sweeps; compare shapes, report the shift
    offset = float(np.nanmedian(cur - np.nanmedian(hist, axis=0)))
    result["offset_db"] = round(offset, 1)
    if abs(offset) > a.margin:
        valid = np.flatnonzero(~np.isnan(cur))
        result["anomalies"].append({
            "kind": "shifted",
            "from_mhz": round(valid[0] * a.grid / 1e6, 1),
            "to_mhz": round((valid[-1] + 1) * a.grid / 1e6, 1),
            "db": round(offset, 1),
        })
    cur = cur - offset
    lo = np.nanquantile(hist, a.quantile, axis=0)
    hi = np.nanquantile(hist, 1 - a.quantile, axis=0)
    with np.errstate(invalid="ignore"):
        kinds = {"stronger": cur > hi + a.margin, "weaker": cur < lo - a.margin}
    usual = {"stronger": hi, "weaker": lo}
    for kind, mask in kinds.items():
        bins = np.flatnonzero(mask)
        # neighbouring bins (one-bin gaps included) form one range
        for run in np.split(bins, np.flatnonzero(np.diff(bins) > 2) + 1) if len(bins) else []:
            peak = run[np.argmax(np.abs(cur[run] - usual[kind][run]))]
            result["anomalies"].append({
                "kind": kind,
                "from_mhz": round(run[0] * a.grid / 1e6, 1),
                "to_mhz": round((run[-1] + 1) * a.grid / 1e6, 1),
                "peak_mhz": round((peak + 0.5) * a.grid / 1e6, 2),
                "db": round(float(cur[peak] + offset), 1),
                "usual_db": round(float(usual[kind][peak] + offset), 1),
            })

# repeat = the sweep before already had an overlapping range of that kind
before = []
if earlier and os.path.exists(earlier[-1][:-4] + ".json"):
    before = json.load(open(earlier[-1][:-4] + ".json"))["anomalies"]
for x in result["anomalies"]:
    x["repeat"] = any(b["kind"] == x["kind"] and b["from_mhz"] <= x["to_mhz"] and x["from_mhz"] <= b["to_mhz"] for b in before)

with open(name + ".json", "w") as out:
    json.dump(result, out)
