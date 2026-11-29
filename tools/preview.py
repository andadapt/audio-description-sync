"""Make a short listening preview: the first N narration clips back to back.

usage: python tools/preview.py E01 [N]  -> output/<show>/<ep>/preview.wav
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import OUT  # noqa: E402
import json, sys
import numpy as np
from scipy.io import wavfile

ep, n = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 20
sr, y = wavfile.read(f"{OUT}/{ep}/narration.wav")
clips = json.load(open(f"{OUT}/{ep}/clips.json"))["clips"][:n]
gap = np.zeros(int(0.7 * sr), dtype=y.dtype)
parts = []
for c in clips:
    parts += [y[int(c["start"] * sr):int(c["end"] * sr)], gap]
wavfile.write(f"{OUT}/{ep}/preview.wav", sr, np.concatenate(parts))
print(f"{len(clips)} clips, {sum(len(p) for p in parts)/sr:.0f}s")
