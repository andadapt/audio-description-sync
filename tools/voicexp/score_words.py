"""Word-level score: each recognised word is narration in a key if its midpoint lies in a key clip
(0.15 s tolerance). Only words where both keys agree are scored. Prediction = the word's phrase.
usage: score_words.py <show> <results dir> <transcript dir> eps..."""
import json, sys, bisect
show, rdir, tdir = sys.argv[1:4]; eps = sys.argv[4:]
def inside(t, clips, tol=0.15):
    return any(c["ad_start"] - tol <= t <= c["ad_end"] + tol for c in clips)
tp = fp = fn = 0; tpt = fpt = fnt = 0.0; errs = []
for ep in eps:
    en = json.load(open(f"output/{show}/{ep}/clips.json"))["clips"]; tx = json.load(open(f"output/{show}/{ep}/text_key.json"))["clips"]
    segs = json.load(open(f"{tdir}/{ep}_transcript.json")); rows = json.load(open(f"{rdir}/{ep}_voice.json"))
    assert len(segs) == len(rows), (ep, len(segs), len(rows))
    for s, r in zip(segs, rows):
        for w in s["words"]:
            m = (w["start"] + w["end"]) / 2; a, b = inside(m, en), inside(m, tx)
            if a != b: continue
            d = w["end"] - w["start"]; p = r["narration"]
            tp += p and a; fp += p and not a; fn += a and not p
            tpt += d * (p and a); fpt += d * (p and not a); fnt += d * (a and not p)
print(f"  words: precision {tp/max(1,tp+fp):6.2%} recall {tp/max(1,tp+fn):6.2%}  (wrong words {fp}, missed words {fn})"
      f" | by time: precision {tpt/max(1e-9,tpt+fpt):6.2%} recall {tpt/max(1e-9,tpt+fnt):6.2%}")
