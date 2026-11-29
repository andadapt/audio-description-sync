"""Measure how the AD mix lines up with the original episode audio over time.

For windows along the AD track, find the time offset into the original audio
using whitened (PHAT) cross-correlation. Prints offset (orig_time - ad_time)
per window, so we can see constant offsets, drift, or edits/cuts.

usage: python tools/align.py work/<show>/wav16/E01_ad.wav work/<show>/wav16/E01_orig.wav
"""
import sys
import numpy as np
from scipy.io import wavfile


def load(path):
    sr, x = wavfile.read(path)
    x = x.astype(np.float32)
    if x.ndim > 1:
        x = x.mean(axis=1)
    return sr, x / (np.abs(x).max() + 1e-9)


def phat_offset(a, b):
    """Return (lag, peak_ratio) such that a[n] ~ b[n + lag]."""
    n = 1 << int(np.ceil(np.log2(len(a) + len(b))))
    A = np.fft.rfft(a, n)
    B = np.fft.rfft(b, n)
    R = np.conj(A) * B
    R /= np.abs(R) + 1e-9
    r = np.fft.irfft(R, n)
    k = int(np.argmax(r))
    peak = r[k]
    # second-best peak away from the main one, as a confidence measure
    r2 = r.copy()
    r2[max(0, k - 50):k + 50] = 0
    ratio = peak / (np.max(r2) + 1e-9)
    lag = k - n if k > n - len(a) else k  # negative lags only down to -len(a)
    return lag, ratio


def main(ad_path, orig_path, win_s=10.0, hop_s=30.0, search_s=40.0):
    sr, ad = load(ad_path)
    sr2, orig = load(orig_path)
    assert sr == sr2
    win, hop, search = int(win_s * sr), int(hop_s * sr), int(search_s * sr)
    print(f"ad {len(ad)/sr:.2f}s  orig {len(orig)/sr:.2f}s")
    for start in range(0, len(ad) - win, hop):
        a = ad[start:start + win]
        if np.std(a) < 1e-3:
            continue
        lo = max(0, start - search)
        b = orig[lo:start + win + search]
        lag, ratio = phat_offset(a, b)
        off = (lo + lag - start) / sr
        print(f"ad {start/sr:7.1f}s  offset {off:+8.3f}s  conf {ratio:5.1f}")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
