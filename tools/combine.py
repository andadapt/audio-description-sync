"""Combine per-segment clues: language-model label + subtitle text match.

usage: python tools/combine.py E01 work/<show>/apple/E01_classified_fs.json
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, OUT  # noqa: E402
import difflib, json, sys
sys.path.insert(0, "tools")
from detect_text import norm_tokens, sub_words
ep, lab_path = sys.argv[1], sys.argv[2]
segs = json.load(open(f"{WORK}/apple/{ep}_transcript.json"))
labels = [l["kind"] for l in json.load(open(lab_path))]
ref = json.load(open(f"{OUT}/{ep}/clips.json"))["clips"]

# token list with segment index
aw = [(i, n) for i, s in enumerate(segs) for w in s["words"] for n in norm_tokens(w["text"])]
sw = sub_words(f"{WORK}/subs_mkv/{ep}.srt")
sm = difflib.SequenceMatcher(None, [n for _, n in aw], [w["n"] for w in sw], autojunk=False)
matched = [0] * len(aw)
for b in sm.get_matching_blocks():
    if b.size >= 2:
        for k in range(b.a, b.a + b.size): matched[k] = 1
frac = {}
for (i, _), m in zip(aw, matched):
    a = frac.setdefault(i, [0, 0]); a[0] += m; a[1] += 1
subfree = [frac.get(i, [0, 1])[0] / frac.get(i, [0, 1])[1] < 0.3 for i in range(len(segs))]

def truth(s):
    d = max(1e-3, s["end"] - s["start"])
    return sum(max(0, min(s["end"], c["ad_end"]) - max(s["start"], c["ad_start"])) for c in ref) / d >= 0.5
T = [truth(s) for s in segs]
def score(name, P):
    tp = sum(p and t for p, t in zip(P, T)); fp = sum(p and not t for p, t in zip(P, T)); fn = sum(t and not p for p, t in zip(P, T))
    print(f"  {name:34s} precision {tp/max(1,tp+fp):4.0%}  recall {tp/max(1,tp+fn):4.0%}  (flagged {tp+fp}, reference {tp+fn})")
lm = [l == "narration" for l in labels]
print(ep)
score("language model alone", lm)
score("subtitles alone (words not in subs)", subfree)
score("both agree", [a and b for a, b in zip(lm, subfree)])
