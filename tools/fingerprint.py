"""Landmark audio fingerprinting (Shazam-style) over a catalog of AD MP3s.

Index: find spectrogram peaks, pair each peak with a few later peaks, and hash
(freq1, freq2, time gap). Store hash -> (episode, time). Lookup is a hash-table
search, so cost barely grows with catalog size.

Query: hash the mic snippet, look up matches, and vote on (episode, time
offset). A real match piles many votes on one offset; chance matches scatter.
Then refine the position with a fine waveform correlation.
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK  # noqa: E402
import os
import sys
import time
import numpy as np
from scipy.ndimage import maximum_filter
from scipy.signal import stft

sys.path.insert(0, os.path.dirname(__file__))
from align import load, phat_offset  # noqa: E402

SR, NFFT, HOP = 16000, 1024, 256           # 16 ms frames
FPS = SR / HOP
PEAK_T, PEAK_F = 11, 11                    # neighbourhood for a local maximum (frames, bins)
FAN, DT_MIN, DT_MAX, DF_MAX = 10, 2, 64, 80  # pairing rules


def peaks(x):
    _, _, Z = stft(x, SR, nperseg=NFFT, noverlap=NFFT - HOP)
    S = np.log(np.abs(Z[4:384]) + 1e-6)     # ~60 Hz - 6 kHz
    S -= np.median(S, axis=1, keepdims=True)  # flatten fixed EQ (speakers, mic)
    m = (S == maximum_filter(S, size=(PEAK_F, PEAK_T))) & (S > 0.5)
    f, t = np.nonzero(m)
    o = np.argsort(t, kind="stable")
    return t[o], f[o]


def hashes(x):
    t, f = peaks(x)
    hs, ts = [], []
    for i in range(len(t)):
        n = 0
        for j in range(i + 1, len(t)):
            dt = t[j] - t[i]
            if dt > DT_MAX:
                break
            if dt < DT_MIN or abs(int(f[j]) - int(f[i])) > DF_MAX:
                continue
            hs.append((int(f[i]) << 16) | (int(f[j]) << 7) | int(dt))
            ts.append(t[i])
            n += 1
            if n >= FAN:
                break
    return np.array(hs, np.int64), np.array(ts, np.int32)


class Catalog:
    def __init__(self):
        self.names, self.audio, H, T, E = [], [], [], [], []
        self.H = self.T = self.E = None
        self._parts = (H, T, E)

    def add(self, name, x):
        h, t = hashes(x)
        H, T, E = self._parts
        H.append(h); T.append(t); E.append(np.full(len(h), len(self.names), np.int16))
        self.names.append(name); self.audio.append(x)

    def build(self):
        H, T, E = (np.concatenate(p) for p in self._parts)
        o = np.argsort(H, kind="stable")
        self.H, self.T, self.E = H[o], T[o], E[o]

    def query(self, q, refine=True):
        h, t = hashes(q)
        lo, hi = np.searchsorted(self.H, h, "left"), np.searchsorted(self.H, h, "right")
        idx = np.concatenate([np.arange(a, b) for a, b in zip(lo, hi)]) if len(h) else np.array([], int)
        if len(idx) == 0:
            return None
        qt = np.repeat(t, hi - lo)
        off = self.T[idx].astype(np.int64) - qt
        key = self.E[idx].astype(np.int64) * 1_000_000 + off + 500_000
        keys, counts = np.unique(key, return_counts=True)
        # Allow +-1 frame jitter when counting votes.
        order = np.argsort(keys)
        keys, counts = keys[order], counts[order]
        smooth = counts.copy()
        smooth[1:] += np.where(np.diff(keys) == 1, counts[:-1], 0)
        smooth[:-1] += np.where(np.diff(keys) == 1, counts[1:], 0)
        k = int(np.argmax(smooth))
        best = smooth[k]
        ep = int(keys[k] // 1_000_000)
        others = smooth[np.abs(keys - keys[k]) > 2]
        second = int(others.max()) if len(others) else 0
        t_ref = (keys[k] % 1_000_000 - 500_000) / FPS
        if refine:
            ref = self.audio[ep]
            a = max(0, int((t_ref - 0.1) * SR))
            lag, conf = phat_offset(q, ref[a:a + len(q) + int(0.2 * SR)])
            t_ref = (a + lag) / SR
        else:
            conf = None
        return {"episode": self.names[ep], "time": t_ref, "votes": int(best), "runner_up": second,
                "verify": conf,
                "query_hashes": int(len(h))}


if __name__ == "__main__":
    t0 = time.time()
    cat = Catalog()
    for ep in sys.argv[1:]:
        cat.add(ep, load(f"{WORK}/wav16/{ep}_ad.wav")[1])
    cat.build()
    print(f"indexed {len(cat.names)} episodes, {len(cat.H):,} hashes in {time.time()-t0:.1f}s")
