"""Compare ways of turning voice-model window scores into phrase decisions.

usage: python tools/voice_rules.py WINDOW_DIR SUFFIX [SUFFIX ...]
reads WINDOW_DIR/<ep>_<suffix>.json (from work/voicemodel), apps/ios/results/<show>/<ep>_pipeline.json,
media/<show>/subs/<ep>.srt and output/<show>/<ep>/clips.json (answer key), for E01 to E03.

Aggregations:
  centre   mean of windows whose centre is inside the phrase (the current rule)
  pad      overlap-weighted mean over the phrase padded by PAD seconds each side
  max      highest window overlapping the padded phrase
The veto drops flagged phrases below VETO; the rescue adds unflagged phrases above RESCUE
with under 30% subtitle words, optionally not during a music (♪) subtitle cue.
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import MEDIA, WORK, OUT, RESULTS  # noqa: E402
import json, re, sys
import numpy as np

EPS = ["E01", "E02", "E03"]
VETO, RESCUE = 0.2, 0.7

def srt_music(ep):
    out = []
    for block in open(f"{MEDIA}/subs/{ep}.srt", encoding="utf-8").read().replace("\r", "").split("\n\n"):
        m = re.search(r"(\d+):(\d+):(\d+),(\d+) --> (\d+):(\d+):(\d+),(\d+)", block)
        if m and "♪" in block:
            g = list(map(int, m.groups()))
            out.append((g[0] * 3600 + g[1] * 60 + g[2] + g[3] / 1000, g[4] * 3600 + g[5] * 60 + g[6] + g[7] / 1000))
    return out

def agg(W, s, how, pad):
    a, b = s["start"], s["end"]
    if how == "centre":
        c = (W[:, 0] + W[:, 1]) / 2
        m = (c >= a) & (c <= b)
        if m.any(): return W[m, 2].mean()
        return W[np.argmin(abs(c - (a + b) / 2)), 2]
    a, b = a - pad, b + pad
    ov = np.clip(np.minimum(W[:, 1], b) - np.maximum(W[:, 0], a), 0, None)
    m = ov > 0
    if how == "max": return W[m, 2].max()
    return (W[m, 2] * ov[m]).sum() / ov[m].sum()

def phrase_conf(ep, segs):
    """Mean recogniser confidence of the Mac transcript's words inside each phrase (None if no words)."""
    words = [w for t in json.load(open(f"{WORK}/apple/{ep}_transcript_conf.json")) for w in t["words"]]
    out = []
    for s in segs:
        c = [w["confidence"] for w in words if s["start"] <= (w["start"] + w["end"]) / 2 <= s["end"]]
        out.append(sum(c) / len(c) if c else None)
    return out

def run(wdir, suffix, how, pad, guard, conf_min=None):
    tp = fp = fn = 0
    wrong = []
    for ep in EPS:
        W = np.array(json.load(open(f"{wdir}/{ep}_{suffix}.json"))["windows"])
        segs = json.load(open(f"{RESULTS}/{ep}_pipeline.json"))
        ref = json.load(open(f"{OUT}/{ep}/clips.json"))["clips"]
        music = srt_music(ep)
        confs = phrase_conf(ep, segs)
        for s, cf in zip(segs, confs):
            d = max(1e-3, s["end"] - s["start"])
            key = sum(max(0, min(s["end"], c["ad_end"]) - max(s["start"], c["ad_start"])) for c in ref) / d >= 0.5
            v = agg(W, s, how, pad)
            in_music = any(s["start"] < e and s["end"] > b for b, e in music)
            clear = conf_min is None or (cf is not None and cf >= conf_min)
            if s["narration"]:
                p = v >= VETO or (conf_min is not None and clear)
            else:
                p = v > RESCUE and s["subtitleMatch"] < 0.3 and not (guard and in_music) and clear
            tp += p and key; fp += p and not key; fn += key and not p
            if p != s["narration"] and p != key:
                wrong.append(f"{'added' if p else 'dropped'} {ep} {s['start']:.0f}s {s['text'][:40]}")
    return tp / (tp + fp), tp / (tp + fn), wrong

wdir = sys.argv[1]
print(f"{'model':8s} {'scoring':12s} {'guard':5s} {'conf':5s} precision recall  wrong changes")
for suffix in sys.argv[2:]:
    for how, pad in [("centre", 0), ("pad", 0.5)]:
        for guard in (False,):
            for cm in (None, 0.8):
                P, R, wrong = run(wdir, suffix, how, pad, guard, cm)
                name = how if how == "centre" else f"{how} {pad}s"
                print(f"{suffix:8s} {name:12s} {'yes' if guard else 'no':5s} {str(cm):5s} {P:8.1%} {R:6.1%}  {len(wrong)}: " + "; ".join(wrong))
