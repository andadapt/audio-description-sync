"""Score per-segment narration labels against the reference clips.

A segment counts as true narration if >= 50% of it lies inside a reference clip
(output/<show>/<ep>/clips.json, AD timeline). Usage:
  python tools/score_segments.py E01 work/<show>/apple/E01_classified.json [--show]
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, OUT  # noqa: E402
import json, sys
ep, path = sys.argv[1], sys.argv[2]
segs = json.load(open(f"{WORK}/apple/{ep}_transcript.json"))
labels = json.load(open(path))
ref = json.load(open(f"{OUT}/{ep}/clips.json"))["clips"]
def inside(s):
    d = max(1e-3, s["end"] - s["start"])
    return sum(max(0, min(s["end"], c["ad_end"]) - max(s["start"], c["ad_start"])) for c in ref) / d >= 0.5
tp = fp = fn = tn = 0
rows = []
for s, l in zip(segs, labels):
    truth, pred = inside(s), l["kind"] == "narration"
    tp += truth and pred; fp += pred and not truth; fn += truth and not pred; tn += not truth and not pred
    if truth != pred: rows.append(("FALSE+" if pred else "MISSED", s["start"], s["text"]))
print(f"{ep}: reference narration segments {tp+fn}, predicted {tp+fp} | precision {tp/max(1,tp+fp):.0%} recall {tp/max(1,tp+fn):.0%}")
if "--show" in sys.argv:
    for kind, t, txt in rows[:45]: print(f"  {kind} {t:7.1f} {txt[:80]}")
