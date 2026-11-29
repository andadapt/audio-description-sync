"""Score the phone pipeline output (AD Lab "Subtitles then labels") against the
video-based answer key, the same way tools/combine.py scores per phrase.

usage: python tools/score_phone.py E01 E02 E03
reads apps/ios/results/<show>/<ep>_pipeline.json and output/<show>/<ep>/clips.json
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import OUT, RESULTS  # noqa: E402
import json, sys

def score(ep):
    segs = json.load(open(f"{RESULTS}/{ep}_pipeline.json"))
    ref = json.load(open(f"{OUT}/{ep}/clips.json"))["clips"]

    def truth(s):
        d = max(1e-3, s["end"] - s["start"])
        return sum(max(0, min(s["end"], c["ad_end"]) - max(s["start"], c["ad_start"])) for c in ref) / d >= 0.5

    T = [truth(s) for s in segs]
    sub = [s["subtitleMatch"] < 0.3 for s in segs]
    both = [s["narration"] for s in segs]
    asked = sum(s["modelLabel"] != "not asked" for s in segs)
    print(f"{ep}: {len(segs)} phrases, {asked} sent to the model ({asked / len(segs):.0%})")
    for name, P in [("subtitles alone", sub), ("subtitles then model", both)]:
        tp = sum(p and t for p, t in zip(P, T)); fp = sum(p and not t for p, t in zip(P, T))
        fn = sum(t and not p for p, t in zip(P, T))
        print(f"  {name:22s} precision {tp / max(1, tp + fp):4.0%}  recall {tp / max(1, tp + fn):4.0%}"
              f"  (flagged {tp + fp}, answer key {tp + fn})")

    try:  # AD Lab "Narrator voice model" output, if copied back
        vsegs = json.load(open(f"{RESULTS}/{ep}_voice.json"))
    except FileNotFoundError:
        return
    VT = [truth(s) for s in vsegs]
    P = [s["narration"] for s in vsegs]
    tp = sum(p and t for p, t in zip(P, VT)); fp = sum(p and not t for p, t in zip(P, VT))
    fn = sum(t and not p for p, t in zip(P, VT))
    print(f"  {'plus voice clue':22s} precision {tp / max(1, tp + fp):4.0%}  recall {tp / max(1, tp + fn):4.0%}"
          f"  (flagged {tp + fp}, answer key {tp + fn})")
    for s in vsegs:
        if s["narration"] != s["narrationBefore"]:
            print(f"    {'added' if s['narration'] else 'dropped':7s} {s['start']:7.1f} voice {s['voice']:.2f}"
                  f" key {int(truth(s))} | {s['text'][:70]}")

for ep in sys.argv[1:]:
    score(ep)
