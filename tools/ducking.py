"""Ducking clue test: does the programme get turned down under narration, and can we
see that from the AD mix alone?

1. True ducking gain, from the clean video audio (as in tools/extract.py), per phrase.
2. Mix-only clues: level in bands where the narrator's voice is weak, in the phrase
   compared with the 2 s before and after it.

usage: python tools/ducking.py OUTDIR E01 E02 E03
reads work/<show>/wav44/<ep>_{ad,orig}.wav, work/<show>/timemap/<ep>.json, apps/ios/results/<show>/<ep>_voice.json
writes OUTDIR/<ep>_duck.json (per-phrase features) and prints separation (AUC) per feature
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, OUT, RESULTS  # noqa: E402
import json, os, sys
import numpy as np
from scipy.ndimage import median_filter
from scipy.signal import stft

sys.path.insert(0, os.path.dirname(__file__))
from align import load  # noqa: E402
from extract import warp  # noqa: E402

NPER, HOP = 2048, 512
BANDS = {"sub 20-90 Hz": (20, 90), "low 90-200 Hz": (90, 200), "top 5-8 kHz": (5000, 8000),
         "air 8-16 kHz": (8000, 16000), "all 20 Hz-16 kHz": (20, 16000)}
CTX, GAP = 2.0, 0.3   # context length either side, and gap between context and phrase

def true_gain(Pm, Po, fps):
    active = Po.sum(0) > np.percentile(Po.sum(0), 30)
    H = median_filter(np.median(Pm[:, active] / (Po[:, active] + 1e-12), axis=1), size=9)
    Pe = H[:, None] * Po
    strong = Pe > np.percentile(Pe, 60, axis=0, keepdims=True)
    with np.errstate(all="ignore"):
        g = np.nanpercentile(np.where(strong, Pm / (Pe + 1e-12), np.nan), 25, axis=0)
    g = np.clip(median_filter(np.nan_to_num(g, nan=1.0), size=int(0.3 * fps) | 1), 0.01, 4.0)
    quiet = Po.sum(0) < np.percentile(Po.sum(0), 10)  # gain is meaningless in silence
    return 10 * np.log10(g), quiet

def features(ep):
    sr, ad = load(f"{WORK}/wav44/{ep}_ad.wav")
    _, orig = load(f"{WORK}/wav44/{ep}_orig.wav")
    tm = json.load(open(f"{WORK}/timemap/{ep}.json"))
    o = warp(orig, sr, tm, len(ad))
    f, _, M = stft(ad, sr, nperseg=NPER, noverlap=NPER - HOP)
    _, _, O = stft(o, sr, nperseg=NPER, noverlap=NPER - HOP)
    Pm, Po = np.abs(M) ** 2, np.abs(O) ** 2
    fps = sr / HOP
    gdb, quiet = true_gain(Pm, Po, fps)
    band_db = {k: 10 * np.log10(Pm[(f >= a) & (f < b)].sum(0) + 1e-10) for k, (a, b) in BANDS.items()}

    def fr(t): return int(np.clip(t * fps, 0, Pm.shape[1] - 1))
    out = []
    for s in json.load(open(f"{RESULTS}/{ep}_voice.json")):
        a, b = fr(s["start"] + 0.1), fr(max(s["start"] + 0.2, s["end"] - 0.1))
        pre = slice(fr(s["start"] - GAP - CTX), fr(s["start"] - GAP))
        post = slice(fr(s["end"] + GAP), fr(s["end"] + GAP + CTX))
        r = dict(s)
        ok = ~quiet[a:b]
        r["trueGainDb"] = float(np.median(gdb[a:b][ok])) if ok.any() else None
        for k, x in band_db.items():
            inside = np.median(x[a:b])
            ctx = [np.median(x[p]) for p in (pre, post) if p.stop > p.start]
            # Drop = how much quieter the phrase is than its louder side (positive = ducked).
            r[f"drop {k}"] = float(max(ctx) - inside) if ctx else 0.0
        out.append(r)
    return out

def auc(pos, neg):
    pos, neg = np.array([p for p in pos if p is not None]), np.array([n for n in neg if n is not None])
    if len(pos) == 0 or len(neg) == 0: return float("nan")
    return float((pos[:, None] > neg[None, :]).mean() + 0.5 * (pos[:, None] == neg[None, :]).mean())

outdir = sys.argv[1]
os.makedirs(outdir, exist_ok=True)
rows = []
for ep in sys.argv[2:]:
    r = features(ep)
    json.dump(r, open(f"{outdir}/{ep}_duck.json", "w"))
    ref = json.load(open(f"{OUT}/{ep}/clips.json"))["clips"]
    for s in r:
        d = max(1e-3, s["end"] - s["start"])
        s["key"] = sum(max(0, min(s["end"], c["ad_end"]) - max(s["start"], c["ad_start"])) for c in ref) / d >= 0.5
        s["ep"] = ep
    rows += r
    print(ep, "done")

conf_n = [s for s in rows if s["narration"] and (s.get("confidence") or 0) >= 0.8]
conf_d = [s for s in rows if s["subtitleMatch"] >= 0.8]
print(f"\nphrases: {len(rows)}; final narration {len(conf_n)} (clear), dialogue in subtitles {len(conf_d)}")
keys = ["trueGainDb"] + [f"drop {k}" for k in BANDS]
for k in keys:
    sign = -1 if k == "trueGainDb" else 1  # lower gain = more ducked
    v = lambda L: [None if s[k] is None else sign * s[k] for s in L]
    med_n = np.median([s[k] for s in conf_n if s[k] is not None])
    med_d = np.median([s[k] for s in conf_d if s[k] is not None])
    print(f"  {k:24s} AUC narration vs dialogue {auc(v(conf_n), v(conf_d)):.3f}  "
          f"(median {med_n:+.1f} dB vs {med_d:+.1f} dB)   answer key AUC "
          f"{auc(v([s for s in rows if s['key']]), v([s for s in rows if not s['key']])):.3f}")
