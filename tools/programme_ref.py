"""Programme-only reference: the AD mix with the describer's voice taken out, so it sounds like what
the TV plays (programme turned down under narration, but no narration). Experiment for sync: the
phone matches the TV against this instead of the AD mix, so checks can keep succeeding while the
describer talks.

voice = Apple voice isolation of the narration clips (`adlab isolate`, AD timeline, exact phase);
in each clip, reference = mix - g * voice with g fitted by least squares (isolation comes out about
2.9 dB quieter than the voice in the mix, g ~ 1.39).

usage: SHOW=<show> python tools/programme_ref.py ISO_DIR
reads media/<show>/ad/<ep>.mp3 (decoded by Core Audio, as the app does) and ISO_DIR/<ep>.caf
writes work/<show>/progref/ad/<ep>.wav (16 kHz mono)
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, SHOW  # noqa: E402
import os, subprocess, sys, tempfile
import numpy as np
from scipy.io import wavfile
from scipy.signal import resample_poly
from scipy.ndimage import uniform_filter1d

iso_dir = sys.argv[1]
out = f"{WORK}/progref/ad"
os.makedirs(out, exist_ok=True)
tmp = tempfile.mkdtemp()
for f in sorted(os.listdir(iso_dir)):
    if not f.endswith(".caf"): continue
    ep = f[:-4]
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16", "-c", "1", f"media/{SHOW}/ad/{ep}.mp3", f"{tmp}/ad.wav"], check=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16", f"{iso_dir}/{f}", f"{tmp}/v.wav"], check=True)
    sr, ad = wavfile.read(f"{tmp}/ad.wav"); _, v = wavfile.read(f"{tmp}/v.wav")
    ad = ad.astype(np.float64); v = v.astype(np.float64)
    n = min(len(ad), len(v)); ad, v = ad[:n], v[:n]
    # Clip extents: the voice is non-zero inside clips but crosses exactly zero now and then, so smooth first.
    on = uniform_filter1d((v != 0).astype(float), int(0.05 * sr)) > 0
    edges = np.flatnonzero(np.diff(np.concatenate([[0], on.astype(int), [0]])))
    gains = []
    y = ad.copy()
    for a, b in zip(edges[::2], edges[1::2]):
        if b - a < sr * 0.2: continue
        g = float(np.clip(np.dot(ad[a:b], v[a:b]) / (np.dot(v[a:b], v[a:b]) + 1e-9), 0.8, 2.0))
        gains.append(g)
        y[a:b] -= g * v[a:b]
    y16 = resample_poly(y, 160, 441)
    wavfile.write(f"{out}/{ep}.wav", 16000, np.clip(y16, -32767, 32767).astype(np.int16))
    print(f"{ep}: {len(gains)} clips, voice gain median {np.median(gains):.2f}")
