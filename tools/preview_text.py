"""Listening preview from the AD mix alone: the first N text-detected clips,
cut straight out of the AD MP3 audio (no separation), with short fades.

usage: python tools/preview_text.py E04 [N]  -> output/<show>/<ep>/preview_mp3_only.wav
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, OUT  # noqa: E402
import json, sys
import numpy as np
from scipy.io import wavfile

ep, n = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 25
sr, y = wavfile.read(f"{WORK}/wav44/{ep}_ad.wav")
clips = json.load(open(f"{OUT}/{ep}/text_clips.json"))["clips"][:n]
fade, gap = int(0.03 * sr), np.zeros(int(0.7 * sr), np.float32)
parts = []
for c in clips:
    seg = y[int(c["ad_start"] * sr):int(c["ad_end"] * sr)].astype(np.float32)
    ramp = np.linspace(0, 1, fade)
    seg[:fade] *= ramp; seg[-fade:] *= ramp[::-1]
    parts += [seg, gap]
wavfile.write(f"{OUT}/{ep}/preview_mp3_only.wav", sr, np.concatenate(parts).astype(np.int16))
for i, c in enumerate(clips, 1):
    print(f"{i:2d} {c['ad_start']:7.1f}s  {c['text']}")
