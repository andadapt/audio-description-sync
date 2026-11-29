"""Clean narration: take the programme out of the AD mix so only the describer's voice is left.

The AD mix is the original soundtrack (EQ'd, turned down under narration) plus the narrator. We
have the original soundtrack (from the video) lined up to well under a millisecond by the time map,
so instead of a spectral mask (tools/extract.py, which leaves "musical noise") we subtract it in the
complex STFT domain, phase included:

    narration(f, t) = mix(f, t) - g(t) * H(f) * orig(f, t)

  H(f)  the fixed EQ and phase difference between the two masters, fitted per 60 s chunk by least
        squares (narration is unrelated to the original, so it averages out).
  g(t)  the ducking gain, fitted per frame by least squares and smoothed over ~60 ms.

Then a gentle spectral clean-up of what is left (residual programme where cancellation is imperfect)
and a gate to the app's narration clips (same joining rules as NarrationPlayer), with short fades.

usage: SHOW=<show> python tools/clean_narration.py [E01 ...] [--report]
writes output/<show>/clean/<ep>.wav (AD timeline, same length as the AD track).
Not used by the app: the app uses Apple voice isolation (Shared/Narration.swift), which needs no
video. Kept as a check for shows where we do have the video.
--report prints how much programme is removed outside narration (cancellation depth).
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, OUT, SHOW  # noqa: E402
import argparse, json, os, subprocess
import numpy as np
from scipy.io import wavfile
from scipy.ndimage import uniform_filter1d
from scipy.signal import stft, istft
from align import load  # noqa: E402
from extract import warp  # noqa: E402

NPER, HOP = 2048, 512
CHUNK_S = 20.0
OVERSUB, FLOOR = 1.5, 0.08      # residual clean-up: how hard, and the least gain kept

ap = argparse.ArgumentParser()
ap.add_argument("eps", nargs="*")
ap.add_argument("--report", action="store_true")
args = ap.parse_args()
eps = args.eps or sorted(f[:-5] for f in os.listdir(f"{WORK}/timemap") if f.endswith(".json") and f[1:3].isdigit())


def clips_for(ep, gap=0.6, pad_start=0.12, pad_end=0.25):
    """The app's narration clips (NarrationPlayer.narrationClips), from the Mac pipeline's final decisions."""
    ph = sorted((s["start"], s["end"]) for s in json.load(open(f"{OUT}/mac/{ep}_voice.json")) if s["narration"])
    out = []
    for a, b in ph:
        a, b = max(0, a - pad_start), b + pad_end
        if out and a - out[-1][1] < gap:
            out[-1][1] = max(out[-1][1], b)
        else:
            out.append([a, b])
    return out


def clean(ep):
    sr, ad = load(f"{WORK}/wav44/{ep}_ad.wav")
    _, orig = load(f"{WORK}/wav44/{ep}_orig.wav")
    tm = json.load(open(f"{WORK}/timemap/{ep}.json"))
    o = warp(orig, sr, tm, len(ad))
    _, _, M = stft(ad, sr, nperseg=NPER, noverlap=NPER - HOP)
    f, _, O = stft(o, sr, nperseg=NPER, noverlap=NPER - HOP)
    fps = sr / HOP
    T = M.shape[1]
    clips = clips_for(ep)
    narr = np.zeros(T, bool)
    for a, b in clips:
        narr[int(a * fps):int(b * fps) + 1] = True

    # 1. Fixed transfer H(f) per chunk, fitted on frames without narration (cleaner), complex.
    H = np.zeros_like(M)
    step = int(CHUNK_S * fps)
    for s in range(0, T, step):
        sl = slice(s, min(T, s + step))
        use = ~narr[sl]
        if use.sum() < 0.2 * (sl.stop - sl.start):
            use = np.ones(sl.stop - sl.start, bool)
        Mc, Oc = M[:, sl][:, use], O[:, sl][:, use]
        H[:, sl] = (np.sum(Mc * np.conj(Oc), 1) / (np.sum(np.abs(Oc) ** 2, 1) + 1e-9))[:, None]
    P = H * O                                   # predicted programme, before ducking

    # 2. Ducking gain per frame (real, least squares over all bins), smoothed.
    num = np.real(np.sum(M * np.conj(P), 0))
    den = np.sum(np.abs(P) ** 2, 0) + 1e-9
    g = np.clip(num / den, 0, 2)
    g = uniform_filter1d(g, 5)
    N = M - g[None, :] * P

    # 3. Residual clean-up: where the predicted programme still explains most of what's left, turn
    # it down (soft, with a floor so speech isn't chewed up).
    Pr = np.abs(g[None, :] * P) ** 2
    R = np.abs(N) ** 2
    resid = 0.03 * Pr                           # assume about -15 dB of programme left after cancellation
    mask = np.clip(1 - OVERSUB * resid / (R + 1e-12), FLOOR, 1)
    mask = uniform_filter1d(mask, 3, axis=1)
    N2 = N * mask

    if args.report:
        quiet = ~narr & (np.abs(P).sum(0) > np.percentile(np.abs(P).sum(0), 40))
        e = lambda X: np.sum(np.abs(X[:, quiet]) ** 2)
        print(f"{ep}: programme removed outside narration: subtraction {10 * np.log10(e(M) / e(N)):.1f} dB, "
              f"with clean-up {10 * np.log10(e(M) / e(N2)):.1f} dB; median ducking gain in narration "
              f"{np.median(g[narr]):.2f}, outside {np.median(g[~narr]):.2f}")

    # 4. Gate to the clips with 30 ms fades.
    gate = uniform_filter1d(narr.astype(float), int(0.03 * fps) | 1)
    _, y = istft(N2 * gate[None, :], sr, nperseg=NPER, noverlap=NPER - HOP)
    y = np.pad(y[:len(ad)], (0, max(0, len(ad) - len(y))))
    # load() normalised both to peak 1; put the narration back at the level it has in the AD mix.
    _, raw = wavfile.read(f"{WORK}/wav44/{ep}_ad.wav")
    raw = raw.astype(np.float32) / 32768
    if raw.ndim > 1: raw = raw.mean(1)
    y = y * (np.abs(raw).max() + 1e-9)
    d = f"{OUT}/clean"
    os.makedirs(d, exist_ok=True)
    wav = f"{d}/{ep}.wav"
    wavfile.write(wav, sr, (np.clip(y, -1, 1) * 32767).astype(np.int16))
    print(f"{ep}: {len(clips)} clips -> {wav}")

for ep in eps:
    clean(ep)
