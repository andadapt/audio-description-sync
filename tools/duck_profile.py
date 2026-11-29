"""Average the true programme gain (from the clean video audio) around isolated narration
starts, to see how deep the AD mix ducks and when. usage: python tools/duck_profile.py"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, OUT  # noqa: E402
import json, sys, os, numpy as np
sys.path.insert(0, "tools")
from scipy.signal import stft
from align import load
from extract import warp
NPER, HOP = 2048, 512
from scipy.ndimage import median_filter
def gain(ep):
    sr, ad = load(f"{WORK}/wav44/{ep}_ad.wav"); _, orig = load(f"{WORK}/wav44/{ep}_orig.wav")
    tm = json.load(open(f"{WORK}/timemap/{ep}.json")); o = warp(orig, sr, tm, len(ad))
    f, _, M = stft(ad, sr, nperseg=NPER, noverlap=NPER-HOP); _, _, O = stft(o, sr, nperseg=NPER, noverlap=NPER-HOP)
    Pm, Po = np.abs(M)**2, np.abs(O)**2; fps = sr/HOP
    active = Po.sum(0) > np.percentile(Po.sum(0), 30)
    H = median_filter(np.median(Pm[:, active]/(Po[:, active]+1e-12), axis=1), size=9)
    Pe = H[:, None]*Po
    # Unsmoothed gain from bins where programme is strong AND outside narrator speech band
    band = (f < 150) | (f > 5000)
    strong = (Pe > np.percentile(Pe, 60, axis=0, keepdims=True)) & band[:, None]
    with np.errstate(all="ignore"):
        g = np.nanpercentile(np.where(strong, Pm/(Pe+1e-12), np.nan), 50, axis=0)
    gdb = 10*np.log10(np.clip(np.nan_to_num(g, nan=1.0), 1e-3, 1e3))
    gdb[Po.sum(0) < np.percentile(Po.sum(0), 15)] = np.nan
    return gdb, fps
T = np.arange(-3, 4.01, 0.25)
prof = []
for ep in ["E01", "E02", "E03"]:
    gdb, fps = gain(ep)
    ref = json.load(open(f"{OUT}/{ep}/clips.json"))["clips"]
    starts = [c["ad_start"] for i, c in enumerate(ref) if i == 0 or c["ad_start"] - ref[i-1]["ad_end"] > 4]
    for s in starts:
        idx = ((s + T) * fps).astype(int)
        if idx[0] < 0 or idx[-1] >= len(gdb): continue
        # median of gain in 0.25 s bins
        prof.append([np.nanmedian(gdb[i:i+int(0.25*fps)]) for i in idx])
P = np.array(prof)
print(len(P), "isolated narration starts (no narration in the 4 s before)")
print("time from narration start (s): median true programme gain (dB), relative to -3 s")
base = np.nanmedian(P[:, 0])
for t, v, q1, q3 in zip(T, np.nanmedian(P, 0), np.nanpercentile(P, 25, 0), np.nanpercentile(P, 75, 0)):
    print(f"  {t:+5.2f}  {v - base:+5.1f}   (middle half {q1 - base:+5.1f} to {q3 - base:+5.1f})")
