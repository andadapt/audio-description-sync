"""Cut training clips for the narrator voice model from the phone pipeline output.

Labels come from the pipeline itself (self-training), not from the answer key:
  narrator: subtitles AND language model both say narration
  other:    at least 80% of the phrase's words are in the subtitles (dialogue)
Only phrases of 1 s or longer are used.

usage: python tools/voice_clips.py OUTDIR E01 E02 E03
reads apps/ios/results/<show>/<ep>_pipeline.json and work/<show>/wav16/<ep>_ad.wav
writes OUTDIR/<ep>/narrator/*.wav and OUTDIR/<ep>/other/*.wav
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, RESULTS  # noqa: E402
import json, os, sys
import numpy as np
from scipy.io import wavfile

out = sys.argv[1]
for ep in sys.argv[2:]:
    sr, x = wavfile.read(f"{WORK}/wav16/{ep}_ad.wav")
    segs = json.load(open(f"{RESULTS}/{ep}_pipeline.json"))
    counts = {"narrator": 0, "other": 0}
    for s in segs:
        if s["end"] - s["start"] < 1.0:
            continue
        if s["narration"] and s["modelLabel"] == "narration":
            label = "narrator"
        elif s["subtitleMatch"] >= 0.8:
            label = "other"
        else:
            continue
        d = os.path.join(out, ep, label)
        os.makedirs(d, exist_ok=True)
        clip = x[int(s["start"] * sr):int(s["end"] * sr)]
        wavfile.write(os.path.join(d, f"{ep}_{s['index']:04d}.wav"), sr, clip.astype(np.int16))
        counts[label] += 1
    print(ep, counts)
