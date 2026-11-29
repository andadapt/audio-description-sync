"""No-subtitles test: narrator voice model trained from language-model labels only.

Round 1 labels: narrator = model said narration, clear (confidence >= 0.8), >= 1 s
                other    = model said dialogue, >= 1 s
Round 2 labels: narrator = round 1 narrator AND round-1 voice score >= 0.5; other as before.
Each round trains in-season on E01 to E03 (work/voicemodel) and scores each episode.

usage: python tools/nosubs.py WORKDIR
reads work/<show>/apple/<ep>_transcript_conf.json, work/<show>/apple/<ep>_lm_all.json, work/<show>/wav16/<ep>_ad.wav,
output/<show>/<ep>/clips.json (answer key, for scoring only)
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, OUT, BIN  # noqa: E402
import json, os, shutil, subprocess, sys
import numpy as np
from scipy.io import wavfile

EPS = ["E01", "E02", "E03"]
work = sys.argv[1]

def load(ep):
    segs = json.load(open(f"{WORK}/apple/{ep}_transcript_conf.json"))
    lm = json.load(open(f"{WORK}/apple/{ep}_lm_all.json"))
    ref = json.load(open(f"{OUT}/{ep}/clips.json"))["clips"]
    out = []
    for s, l in zip(segs, lm):
        c = [w["confidence"] for w in s["words"] if w.get("confidence") is not None]
        d = max(1e-3, s["end"] - s["start"])
        key = sum(max(0, min(s["end"], r["ad_end"]) - max(s["start"], r["ad_start"])) for r in ref) / d >= 0.5
        out.append({"start": s["start"], "end": s["end"], "text": s["text"], "lm": l["kind"],
                    "conf": sum(c) / len(c) if c else 0.0, "key": key})
    return out

data = {ep: load(ep) for ep in EPS}

def voice_scores(W, segs):
    c = (W[:, 0] + W[:, 1]) / 2
    out = []
    for s in segs:
        m = (c >= s["start"]) & (c <= s["end"])
        out.append(W[m, 2].mean() if m.any() else W[np.argmin(abs(c - (s["start"] + s["end"]) / 2)), 2])
    return out

def train_and_score(rnd, narrator_ok):
    clipdir = os.path.join(work, f"round{rnd}")
    shutil.rmtree(clipdir, ignore_errors=True)
    counts = {"narrator": 0, "other": 0}
    for ep in EPS:
        sr, x = wavfile.read(f"{WORK}/wav16/{ep}_ad.wav")
        for i, s in enumerate(data[ep]):
            if s["end"] - s["start"] < 1.0: continue
            if narrator_ok(ep, i, s): label = "narrator"
            elif s["lm"] == "dialogue": label = "other"
            else: continue
            d = os.path.join(clipdir, ep, label); os.makedirs(d, exist_ok=True)
            wavfile.write(os.path.join(d, f"{ep}_{i:04d}.wav"), sr, x[int(s["start"] * sr):int(s["end"] * sr)])
            counts[label] += 1
    print(f"round {rnd}: training clips {counts}")
    for ep in EPS:
        wj = os.path.join(work, f"{ep}_r{rnd}.json")
        subprocess.run([f"{BIN}/voicemodel", clipdir, wj, f"{WORK}/wav16/{ep}_ad.wav", *EPS], check=True, capture_output=True)
        W = np.array(json.load(open(wj))["windows"])
        for s, v in zip(data[ep], voice_scores(W, data[ep])):
            s[f"v{rnd}"] = v

def pr(rule):
    tp = fp = fn = 0
    for ep in EPS:
        for s in data[ep]:
            p = rule(s); tp += p and s["key"]; fp += p and not s["key"]; fn += s["key"] and not p
    return f"precision {tp / max(1, tp + fp):5.1%}  recall {tp / max(1, tp + fn):5.1%}  (flagged {tp + fp})"

# How clean are the round-1 narrator labels?
lab = [s for ep in EPS for s in data[ep] if s["lm"] == "narration" and s["conf"] >= 0.8 and s["end"] - s["start"] >= 1]
print(f"round 1 narrator labels that the answer key agrees with: {sum(s['key'] for s in lab) / len(lab):.0%}")

train_and_score(1, lambda ep, i, s: s["lm"] == "narration" and s["conf"] >= 0.8)
ROUNDS = 3
for r in range(2, ROUNDS + 1):
    prev = f"v{r - 1}"
    ok = lambda ep, i, s, prev=prev: s["lm"] == "narration" and s["conf"] >= 0.8 and s[prev] >= 0.5
    lab = [s for ep in EPS for s in data[ep] if s["end"] - s["start"] >= 1 and ok(ep, 0, s)]
    print(f"round {r} narrator labels that the answer key agrees with: {sum(s['key'] for s in lab) / len(lab):.0%}")
    train_and_score(r, ok)

clear = lambda s: s["conf"] >= 0.8
rules = {
    "language model alone": lambda s: s["lm"] == "narration",
}
for r in range(1, ROUNDS + 1):
    v = f"v{r}"
    rules[f"round {r}: voice alone > 0.5"] = lambda s, v=v: s[v] > 0.5
    for t in (0.3, 0.5, 0.7):
        rules[f"round {r}: model AND voice > {t}"] = lambda s, v=v, t=t: s["lm"] == "narration" and s[v] > t
    rules[f"round {r}: model AND voice > 0.5, plus voice > 0.9 and clear"] = (
        lambda s, v=v: (s["lm"] == "narration" and s[v] > 0.5) or (s[v] > 0.9 and clear(s)))
print()
for name, rule in rules.items():
    print(f"  {name:58s} {pr(rule)}")
json.dump(data, open(os.path.join(work, "nosubs_phrases.json"), "w"))
