"""Build a synthetic AD mix with known narration, to measure extraction quality.

Takes an original episode, inserts TTS narration clips at known times, ducks
the programme under them, cuts 1 s at an 'act break', speeds it up by 25 ppm.
Writes work/<show>/wav44/SYN_orig.wav, work/syn/SYN_mix.wav, work/syn/truth.json and
the true narration on the AD timeline (work/syn/SYN_truth.wav).

usage: python tools/make_synthetic.py E03 work/syn/n*.aiff
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK  # noqa: E402
import json, subprocess, sys
import numpy as np
from scipy.io import wavfile

SR = 44100
ep, tts = sys.argv[1], sorted(sys.argv[2:], key=lambda p: int(p.split("/n")[-1].split(".")[0]))
sr, o = wavfile.read(f"{WORK}/wav44/{ep}_orig.wav")
o = o[: 300 * SR].astype(np.float32) / 32768
wavfile.write(f"{WORK}/wav44/SYN_orig.wav", SR, (o * 32767).astype(np.int16))

# AD timeline: drop 1 s at t=150 s (act break)
mix = np.concatenate([o[:150 * SR], o[151 * SR:]]).copy()
truth = np.zeros_like(mix)
duck = np.ones_like(mix)
clips, rng = [], np.random.default_rng(1)
for k, p in enumerate(tts):
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", p, "-ac", "1", "-ar", str(SR), "-f", "s16le", "-"],
                         capture_output=True).stdout
    n = np.frombuffer(raw, np.int16).astype(np.float32) / 32768
    n *= 0.25 / (np.abs(n).max() + 1e-9)
    t0 = int((10 + k * 28 + rng.uniform(0, 8)) * SR)
    truth[t0:t0 + len(n)] += n
    ramp = np.minimum(1, np.minimum(np.arange(len(n) + SR) / (0.2 * SR), np.arange(len(n) + SR)[::-1] / (0.2 * SR)))
    duck[t0 - SR // 2:t0 + len(n) + SR // 2] = np.minimum(duck[t0 - SR // 2:t0 + len(n) + SR // 2], 1 - 0.6 * ramp)
    clips.append({"ad_start": t0 / SR, "ad_end": (t0 + len(n)) / SR})
mix = mix * duck * 0.8 + truth
# 25 ppm speed change: resample
idx = np.arange(0, len(mix) - 1, 1 + 25e-6)
mix, truth = np.interp(idx, np.arange(len(mix)), mix), np.interp(idx, np.arange(len(truth)), truth)
for c in clips:
    c["ad_start"] /= 1 + 25e-6; c["ad_end"] /= 1 + 25e-6
wavfile.write(f"{WORK}/syn/SYN_mix.wav", SR, (np.clip(mix, -1, 1) * 32767).astype(np.int16))
wavfile.write(f"{WORK}/syn/SYN_truth.wav", SR, (truth * 32767).astype(np.int16))
json.dump(clips, open(f"{WORK}/syn/truth.json", "w"), indent=1)
print(len(clips), "clips inserted")
