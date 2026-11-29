"""Decode a show's media into the mono WAVs the analysis scripts use.

  media/<show>/ad/<ep>.mp3      -> work/<show>/wav16/<ep>_ad.wav   and wav44/<ep>_ad.wav
  media/<show>/video/<ep>.*     -> work/<show>/wav16/<ep>_orig.wav and wav44/<ep>_orig.wav

usage: SHOW=bobs-burgers-s15 .venv/bin/python -I tools/decode.py [E01 E02 ...]   (default: every AD file)
Existing WAVs are skipped. Needs Homebrew ffmpeg.
"""
import glob, os, subprocess, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from paths import MEDIA, WORK  # noqa: E402

eps = sys.argv[1:] or sorted(os.path.splitext(os.path.basename(p))[0] for p in glob.glob(f"{MEDIA}/ad/*.mp3"))
for rate, sub in ((16000, "wav16"), (44100, "wav44")):
    os.makedirs(f"{WORK}/{sub}", exist_ok=True)
for ep in eps:
    sources = {"ad": f"{MEDIA}/ad/{ep}.mp3"}
    video = sorted(glob.glob(f"{MEDIA}/video/{ep}.*"))
    if video:
        sources["orig"] = video[0]
    for kind, src in sources.items():
        for rate, sub in ((16000, "wav16"), (44100, "wav44")):
            dst = f"{WORK}/{sub}/{ep}_{kind}.wav"
            if os.path.exists(dst):
                continue
            subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", src, "-map", "a:0", "-ac", "1", "-ar", str(rate), dst], check=True)
    print(ep, "decoded:", ", ".join(sources))
