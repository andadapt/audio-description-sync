"""Score the narrator voice model against the phone pipeline and the answer key.

usage: python tools/score_voice.py WINDOWS_JSON EP [--list]
Each phrase's voice score is the mean narrator probability of the windows whose
centre falls inside it.
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import OUT, RESULTS  # noqa: E402
import json, sys
import numpy as np

wpath, ep = sys.argv[1], sys.argv[2]
show = "--list" in sys.argv
W = np.array(json.load(open(wpath))["windows"])
centres = (W[:, 0] + W[:, 1]) / 2
segs = json.load(open(f"{RESULTS}/{ep}_pipeline.json"))
ref = json.load(open(f"{OUT}/{ep}/clips.json"))["clips"]

def key(s):
    d = max(1e-3, s["end"] - s["start"])
    return sum(max(0, min(s["end"], c["ad_end"]) - max(s["start"], c["ad_start"])) for c in ref) / d >= 0.5

def voice(s):
    m = (centres >= s["start"]) & (centres <= s["end"])
    if not m.any():  # phrase shorter than a window: use the nearest window
        return float(W[np.argmin(abs(centres - (s["start"] + s["end"]) / 2)), 2])
    return float(W[m, 2].mean())

for s in segs:
    s["voice"], s["key"] = voice(s), key(s)

def auc(pos, neg):
    if not pos or not neg: return float("nan")
    pos, neg = np.array(pos), np.array(neg)
    return float(((pos[:, None] > neg[None, :]).mean() + 0.5 * (pos[:, None] == neg[None, :]).mean()))

def pr(P, T):
    tp = sum(p and t for p, t in zip(P, T)); fp = sum(p and not t for p, t in zip(P, T))
    fn = sum(t and not p for p, t in zip(P, T))
    return f"precision {tp / max(1, tp + fp):4.0%}  recall {tp / max(1, tp + fn):4.0%}  (flagged {tp + fp})"

T = [s["key"] for s in segs]
print(f"{ep}: {len(segs)} phrases")
print(f"  voice score separates pipeline narration from the rest: AUC "
      f"{auc([s['voice'] for s in segs if s['narration']], [s['voice'] for s in segs if not s['narration']]):.3f}")
print(f"  voice score separates answer-key narration from the rest: AUC "
      f"{auc([s['voice'] for s in segs if s['key']], [s['voice'] for s in segs if not s['key']]):.3f}")
print(f"  pipeline as is:                 {pr([s['narration'] for s in segs], T)}")
print(f"  voice alone (> 0.5):            {pr([s['voice'] > 0.5 for s in segs], T)}")
for lo in (0.2, 0.3):
    print(f"  pipeline, drop if voice < {lo}:  {pr([s['narration'] and s['voice'] >= lo for s in segs], T)}")
for hi in (0.7, 0.8):
    P = [s["narration"] or (s["voice"] > hi and s["subtitleMatch"] < 0.3) for s in segs]
    print(f"  pipeline, add if voice > {hi} and not in subtitles: {pr(P, T)}")

if show:
    print("\nFlagged by pipeline but not in answer key:")
    for s in segs:
        if s["narration"] and not s["key"]:
            print(f"  {s['start']:7.1f} voice {s['voice']:.2f} | {s['text'][:90]}")
    print("\nIn answer key, not flagged, not in subtitles (sub < 0.3):")
    for s in segs:
        if s["key"] and not s["narration"] and s["subtitleMatch"] < 0.3:
            print(f"  {s['start']:7.1f} voice {s['voice']:.2f} | {s['text'][:90]}")
    print("\nNot flagged, voice > 0.7:")
    for s in segs:
        if not s["narration"] and s["voice"] > 0.7:
            print(f"  {s['start']:7.1f} voice {s['voice']:.2f} sub {s['subtitleMatch']:.2f} key {int(s['key'])} | {s['text'][:80]}")
    print("\nFlagged, voice < 0.3:")
    for s in segs:
        if s["narration"] and s["voice"] < 0.3:
            print(f"  {s['start']:7.1f} voice {s['voice']:.2f} key {int(s['key'])} | {s['text'][:80]}")
