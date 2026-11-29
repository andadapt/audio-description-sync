"""Build a time map from the AD track's timeline to the original audio's timeline.

The AD recordings run at a very slightly different speed (~25 ppm drift) and
have small cuts/insertions at act breaks (jumps of 0.3-1 s). We model that as
piecewise-linear segments: orig_time = ad_time + (a + b * ad_time) within each
segment, with exact switch points found at frame resolution.

usage: python tools/timemap.py E01   -> writes work/<show>/timemap/E01.json
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK  # noqa: E402
import json
import os
import sys
import numpy as np
from scipy.signal import stft

sys.path.insert(0, os.path.dirname(__file__))
from align import load, phat_offset  # noqa: E402

WIN_S, HOP_S, SEARCH_S, MIN_CONF = 4.0, 1.0, 6.0, 4.0
JUMP_S = 0.03  # offsets differing by more than this belong to different segments


def measure(ad, orig, sr):
    win, hop, search = int(WIN_S * sr), int(HOP_S * sr), int(SEARCH_S * sr)
    pts = []
    for start in range(0, len(ad) - win, hop):
        a = ad[start:start + win]
        if np.std(a) < 1e-3:
            continue
        lo = max(0, start - search)
        lag, conf = phat_offset(a, orig[lo:start + win + search])
        if conf >= MIN_CONF:
            pts.append(((start + win / 2) / sr, (lo + lag - start) / sr))
    return np.array(pts)


def segment(pts):
    """Group measurement points into runs of consistent offset; drop outliers."""
    segs, cur = [], [pts[0]]
    for t, o in pts[1:]:
        ref = np.median([p[1] for p in cur[-5:]])
        if abs(o - ref) <= JUMP_S:
            cur.append((t, o))
        else:
            segs.append(np.array(cur))
            cur = [(t, o)]
    segs.append(np.array(cur))
    # isolated points are outliers unless they're long-lived; merge back runs
    segs = [s for s in segs if len(s) >= 3]
    merged = [segs[0]]
    for s in segs[1:]:
        if abs(np.median(s[:, 1]) - np.median(merged[-1][:, 1])) <= JUMP_S:
            merged[-1] = np.vstack([merged[-1], s])
        else:
            merged.append(s)
    out = []
    for s in merged:
        if len(s) >= 4:
            b, a = np.polyfit(s[:, 0], s[:, 1], 1)
        else:
            a, b = float(np.median(s[:, 1])), 0.0
        out.append({"t0": float(s[0, 0]), "t1": float(s[-1, 0]), "a": float(a), "b": float(b),
                    "n": int(len(s))})
    return out


def frame_error(ad, orig, sr, seg, t_lo, t_hi, nper=512):
    """Per-frame log-spectral error between AD and orig shifted by seg's offset."""
    i0, i1 = int(t_lo * sr), int(t_hi * sr)
    n = np.arange(i0, i1)
    t = n / sr
    src = (t + seg["a"] + seg["b"] * t) * sr
    o = np.interp(src, np.arange(len(orig)), orig, left=0, right=0)
    _, _, A = stft(ad[i0:i1], sr, nperseg=nper)
    _, _, O = stft(o, sr, nperseg=nper)
    la, lo = np.log(np.abs(A) + 1e-4), np.log(np.abs(O) + 1e-4)
    return np.mean(np.abs(la - lo), axis=0), nper // 2


def refine_switches(ad, orig, sr, segs):
    """Find the exact frame where each segment hands over to the next."""
    for s, nxt in zip(segs, segs[1:]):
        lo, hi = s["t1"] - WIN_S, nxt["t0"] + WIN_S
        ea, hop = frame_error(ad, orig, sr, s, lo, hi)
        eb, _ = frame_error(ad, orig, sr, nxt, lo, hi)
        m = min(len(ea), len(eb))
        cost = np.concatenate([[0], np.cumsum(ea[:m])]) + \
            np.concatenate([np.cumsum(eb[:m][::-1])[::-1], [0]])
        k = int(np.argmin(cost))
        switch = lo + k * hop / sr
        s["end"] = nxt["start"] = round(switch, 4)
    segs[0]["start"] = 0.0
    segs[-1]["end"] = len(ad) / sr
    return [{"start": s["start"], "end": s["end"], "a": s["a"], "b": s["b"]} for s in segs]


def build(ep):
    sr, ad = load(f"{WORK}/wav16/{ep}_ad.wav")
    _, orig = load(f"{WORK}/wav16/{ep}_orig.wav")
    pts = measure(ad, orig, sr)
    segs = refine_switches(ad, orig, sr, segment(pts))
    resid = []
    for t, o in pts:
        s = next(s for s in segs if s["start"] <= t <= s["end"]) if any(
            s["start"] <= t <= s["end"] for s in segs) else segs[-1]
        resid.append(o - (s["a"] + s["b"] * t))
    resid = np.abs(resid)
    return {"episode": ep, "ad_duration": len(ad) / sr, "orig_duration": len(orig) / sr,
            "segments": segs,
            "fit": {"points": int(len(pts)), "median_err_ms": float(np.median(resid) * 1000),
                    "p95_err_ms": float(np.percentile(resid, 95) * 1000)}}


def orig_time(tm, t):
    """Map AD-timeline seconds (array) to original-timeline seconds."""
    t = np.asarray(t, dtype=np.float64)
    out = np.empty_like(t)
    for s in tm["segments"]:
        m = (t >= s["start"]) & (t <= s["end"])
        out[m] = t[m] + s["a"] + s["b"] * t[m]
    return out


if __name__ == "__main__":
    os.makedirs(f"{WORK}/timemap", exist_ok=True)
    for ep in sys.argv[1:]:
        tm = build(ep)
        with open(f"{WORK}/timemap/{ep}.json", "w") as f:
            json.dump(tm, f, indent=2)
        print(ep, json.dumps(tm["fit"]))
        for s in tm["segments"]:
            print(f"   {s['start']:8.2f} - {s['end']:8.2f}s  offset {s['a']:+.3f}s"
                  f"  drift {s['b']*1e6:+.1f} ppm")
