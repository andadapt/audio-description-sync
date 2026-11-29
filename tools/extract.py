"""Extract the audio-description narration from an AD mix.

Steps:
 1. Warp the original episode audio onto the AD track's timeline (time map).
 2. In the STFT domain, estimate a fixed EQ curve (mix vs original) and a
    slowly varying gain (the AD mix ducks the programme under narration).
 3. Subtract the expected programme energy from the mix (soft spectral mask).
 4. Find narration regions from the residual energy; write a narration-only
    WAV (silence between clips) and a JSON/TSV clip list.

usage: python tools/extract.py E01 [E02 ...]
inputs:  work/<show>/wav44/<ep>_ad.wav, work/<show>/wav44/<ep>_orig.wav, work/<show>/timemap/<ep>.json
outputs: output/<show>/<ep>/narration.wav, output/<show>/<ep>/clips.json, output/<show>/<ep>/clips.tsv
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, OUT  # noqa: E402
import json
import os
import sys
import numpy as np
from scipy.io import wavfile
from scipy.ndimage import median_filter, uniform_filter1d, binary_closing, binary_opening
from scipy.signal import stft, istft

sys.path.insert(0, os.path.dirname(__file__))
from align import load  # noqa: E402
from timemap import orig_time  # noqa: E402

NPER, HOP = 2048, 512
OVERSUB = 2.0          # how hard to subtract the programme (power units)
SPEECH = (200, 4000)   # Hz band used for narration detection
MIN_CLIP_S, GAP_S, PAD_S = 0.4, 0.6, 0.15


def warp(orig, sr, tm, n):
    t = np.arange(n) / sr
    return np.interp(orig_time(tm, t) * sr, np.arange(len(orig)), orig, left=0, right=0)


def extract(ep):
    sr, ad = load(f"{WORK}/wav44/{ep}_ad.wav")
    _, orig = load(f"{WORK}/wav44/{ep}_orig.wav")
    tm = json.load(open(f"{WORK}/timemap/{ep}.json"))
    o = warp(orig, sr, tm, len(ad))

    f, _, M = stft(ad, sr, nperseg=NPER, noverlap=NPER - HOP)
    _, _, O = stft(o, sr, nperseg=NPER, noverlap=NPER - HOP)
    Pm, Po = np.abs(M) ** 2, np.abs(O) ** 2
    fps = sr / HOP

    # Fixed EQ: per-bin median power ratio over frames where both are active.
    active = (Po.sum(0) > np.percentile(Po.sum(0), 30))
    H = np.median(Pm[:, active] / (Po[:, active] + 1e-12), axis=1)
    H = median_filter(H, size=9)
    Pe = H[:, None] * Po  # expected programme power in the mix (before ducking)

    # Time-varying gain (ducking): low percentile of per-bin ratio, in bins where
    # the programme is strong, so narration (which only adds energy) doesn't bias it.
    strong = Pe > np.percentile(Pe, 60, axis=0, keepdims=True)
    ratio = np.where(strong, Pm / (Pe + 1e-12), np.nan)
    with np.errstate(all="ignore"):
        g = np.nanpercentile(ratio, 25, axis=0)
    g = np.nan_to_num(g, nan=1.0)
    g = np.clip(median_filter(g, size=int(0.3 * fps) | 1), 0.01, 4.0)
    Pe = Pe * g[None, :]

    # Soft mask: keep energy the programme can't explain.
    R = np.maximum(Pm - OVERSUB * Pe, 0)
    mask = np.sqrt(R / (Pm + 1e-12))
    N = mask * M

    # Narration detection: residual speech-band energy vs mix energy.
    band = (f >= SPEECH[0]) & (f <= SPEECH[1])
    er = uniform_filter1d(R[band].sum(0), int(0.1 * fps))
    em = uniform_filter1d(Pm[band].sum(0), int(0.1 * fps))
    frac = er / (em + 1e-12)
    loud = 10 * np.log10(er + 1e-12)
    floor = np.percentile(loud, 20)
    voiced = (frac > 0.35) & (loud > floor + 10)
    voiced = binary_closing(voiced, np.ones(int(GAP_S * fps)))
    voiced = binary_opening(voiced, np.ones(int(MIN_CLIP_S * fps)))

    edges = np.flatnonzero(np.diff(np.concatenate([[0], voiced.astype(int), [0]])))
    clips = []
    for s, e in zip(edges[::2], edges[1::2]):
        t0, t1 = max(0, s / fps - PAD_S), e / fps + PAD_S
        clips.append({"ad_start": round(t0, 3), "ad_end": round(t1, 3),
                      "start": round(float(orig_time(tm, [t0])[0]), 3),
                      "end": round(float(orig_time(tm, [t1])[0]), 3)})

    # Gate the residual to detected clips (with short fades) to kill musical noise.
    gate = np.zeros(N.shape[1])
    for c in clips:
        gate[int(c["ad_start"] * fps):int(c["ad_end"] * fps) + 1] = 1
    gate = uniform_filter1d(gate, int(0.05 * fps) | 1)
    _, y = istft(N * gate[None, :], sr, nperseg=NPER, noverlap=NPER - HOP)
    y = y[:len(ad)]
    peak = np.abs(y).max() + 1e-9
    y = (y / peak * 0.9 * 32767).astype(np.int16)

    out = f"{OUT}/{ep}"
    os.makedirs(out, exist_ok=True)
    wavfile.write(f"{out}/narration_ad_timeline.wav", sr, y)
    # Same narration, re-timed onto the original video's timeline.
    t_orig = np.arange(int(tm["orig_duration"] * sr)) / sr
    inv_src = np.interp(t_orig, orig_time(tm, np.arange(len(ad)) / sr), np.arange(len(ad)) / sr)
    yv = np.interp(inv_src * sr, np.arange(len(y)), y.astype(np.float32), left=0, right=0)
    wavfile.write(f"{out}/narration.wav", sr, yv.astype(np.int16))

    json.dump({"episode": ep, "timeline": "original video (seconds)", "clips": clips},
              open(f"{out}/clips.json", "w"), indent=2)
    with open(f"{out}/clips.tsv", "w") as fh:
        fh.write("n\tstart\tend\tduration\n")
        for i, c in enumerate(clips, 1):
            fh.write(f"{i}\t{c['start']:.2f}\t{c['end']:.2f}\t{c['end']-c['start']:.2f}\n")
    total = sum(c["end"] - c["start"] for c in clips)
    print(f"{ep}: {len(clips)} clips, {total:.0f}s of narration "
          f"({100*total/tm['orig_duration']:.0f}% of episode), median gain {np.median(g):.2f}")


if __name__ == "__main__":
    for ep in sys.argv[1:]:
        extract(ep)
