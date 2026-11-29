"""Simulated mic-sync test.

Take snippets of the ORIGINAL episode audio (what the TV plays, no AD), make
them sound like a phone mic across a room (speaker/mic band limits, room
reverb, background chatter and hiss), then find each snippet's position in the
AD MP3. Ground truth comes from the time map. This only needs the MP3 as the
reference; the video audio is used to fake the TV.

usage: python tools/sync_sim.py E02 [E04 ...]
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK  # noqa: E402
import json
import os
import sys
import numpy as np
from scipy.signal import butter, sosfilt, fftconvolve

sys.path.insert(0, os.path.dirname(__file__))
from align import load, phat_offset  # noqa: E402
from timemap import orig_time  # noqa: E402

SR = 16000
rng = np.random.default_rng(7)


def room(x, snr_db, rt60=0.5):
    """Band-limit, reverberate and add noise (babble from another episode + hiss)."""
    x = sosfilt(butter(4, [150, 6000], "bandpass", fs=SR, output="sos"), x)
    n = int(rt60 * SR)
    ir = rng.standard_normal(n) * np.exp(-6.9 * np.arange(n) / n)
    ir[0] = 8.0  # direct path
    y = fftconvolve(x, ir)[:len(x)]
    y /= np.std(y) + 1e-9
    return y


FPS = 50  # coarse feature frame rate


def features(x):
    """Log band-energy change over time (32 bands, 20 ms frames), per-band normalised.
    Onset patterns survive speakers, rooms and ducking better than raw waveforms."""
    from scipy.signal import stft
    _, _, Z = stft(x, SR, nperseg=1024, noverlap=1024 - SR // FPS)
    P = np.abs(Z[8:400]) ** 2  # ~125 Hz - 6.25 kHz
    edges = np.geomspace(1, P.shape[0], 33).astype(int)
    B = np.log(np.stack([P[a:b].sum(0) for a, b in zip(edges[:-1], edges[1:])]) + 1e-8)
    D = np.diff(B, axis=1)
    D -= D.mean(1, keepdims=True)
    return D / (D.std(1, keepdims=True) + 1e-9)


def coarse(qf, rf):
    """Best lag (frames) of query features within reference features."""
    n = 1 << int(np.ceil(np.log2(rf.shape[1] + qf.shape[1])))
    r = np.zeros(n)
    for qb, rb in zip(qf, rf):
        r += np.fft.irfft(np.conj(np.fft.rfft(qb, n)) * np.fft.rfft(rb, n), n)
    r = r[:rf.shape[1] - qf.shape[1]]
    k = int(np.argmax(r))
    z = (r[k] - np.median(r)) / (np.std(r) + 1e-9)
    return k, z


def ad_from_orig(tm, t_orig):
    grid = np.arange(0, tm["ad_duration"], 0.01)
    return np.interp(t_orig, orig_time(tm, grid), grid)


def main(eps, lengths=(2, 4, 8), trials=40, snr_db=5):
    _, babble = load(f"{WORK}/wav16/E03_orig.wav")
    for ep in eps:
        _, ad = load(f"{WORK}/wav16/{ep}_ad.wav")
        rf = features(ad)
        _, orig = load(f"{WORK}/wav16/{ep}_orig.wav")
        tm = json.load(open(f"{WORK}/timemap/{ep}.json"))
        for L in lengths:
            errs, n = [], int(L * SR)
            for _ in range(trials):
                t0 = rng.uniform(40, len(orig) / SR - 40)
                q = room(orig[int(t0 * SR):int(t0 * SR) + n], snr_db)
                b = babble[rng.integers(0, len(babble) - n):][:n]
                noise = b / (np.std(b) + 1e-9) + 0.3 * rng.standard_normal(n)
                q = q + noise / np.std(noise) * 10 ** (-snr_db / 20)
                # Stage 1: whole-episode coarse search on spectral features.
                k, z = coarse(features(q), rf)
                # Stage 2: fine waveform match within +-0.5 s of the coarse hit.
                lo = max(0, int((k / FPS - 0.5) * SR))
                lag, conf = phat_offset(q, ad[lo:lo + n + SR])
                lag += lo
                truth = ad_from_orig(tm, t0)
                errs.append((lag / SR - truth, conf))
            e = np.array([abs(x[0]) for x in errs])
            ok = e < 0.05
            print(f"{ep} {L}s snippets @ {snr_db} dB SNR: {ok.mean()*100:3.0f}% found "
                  f"(within 50 ms); median error of those {np.median(e[ok])*1000 if ok.any() else float('nan'):.1f} ms")


if __name__ == "__main__":
    main(sys.argv[1:])
