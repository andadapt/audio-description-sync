"""Try voice-model training variants and decision rules on one show (SHOW env), in-season.

Training variants (narrator = subtitles and model agree; other = >= 80% of words in subtitles):
  current   narrator: >= 1 s, confidence >= 0.8; other: all, >= 1 s         (what the app does now)
  balanced  as current, but other subsampled to 3x the narrator count
  short     narrator >= 0.4 s (short clips padded to 1 s around their centre), other balanced 3x
  short-any as short, but narrator clips need no confidence
Decision rules on top of the pipeline (subtitles then model):
  none      pipeline as is
  app       veto if voice < 0.2 and confidence < 0.8; rescue if voice > 0.7, clear, not in subs
  veto0.05  as app, veto threshold 0.05
  rescue    rescue only, no veto

usage: SHOW=bobs-burgers-s15 RESULTS_DIR=output/bobs-burgers-s15/mac python tools/voice_experiment.py SCRATCH E01 E02 ...
reads RESULTS/<ep>_pipeline.json, work/<show>/wav16/<ep>_ad.wav, output/<show>/<ep>/clips.json
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, OUT, RESULTS, BIN, SHOW  # noqa: E402
import json, os, random, shutil, subprocess, sys
import numpy as np
from scipy.io import wavfile

scratch, eps = sys.argv[1], sys.argv[2:]
data = {}
for ep in eps:
    segs = json.load(open(f"{RESULTS}/{ep}_pipeline.json"))
    ref = json.load(open(f"{OUT}/{ep}/clips.json"))["clips"]
    for s in segs:
        d = max(1e-3, s["end"] - s["start"])
        s["key"] = sum(max(0, min(s["end"], c["ad_end"]) - max(s["start"], c["ad_start"])) for c in ref) / d >= 0.5
        s["conf"] = s.get("confidence") if s.get("confidence") is not None else 0.0
    data[ep] = segs

def variant_labels(name):
    rng = random.Random(1)
    nar, oth = [], []
    for ep in eps:
        for s in data[ep]:
            dur = s["end"] - s["start"]
            agree = s["narration"] and s["modelLabel"] == "narration"
            if name in ("current", "balanced"):
                if agree and dur >= 1 and s["conf"] >= 0.8: nar.append((ep, s))
            elif name == "short":
                if agree and dur >= 0.4 and s["conf"] >= 0.8: nar.append((ep, s))
            elif name == "short-any":
                if agree and dur >= 0.4: nar.append((ep, s))
            if s["subtitleMatch"] >= 0.8 and dur >= 1: oth.append((ep, s))
    if name != "current":
        rng.shuffle(oth); oth = oth[:3 * len(nar)]
    return nar, oth

def train_and_score(name):
    nar, oth = variant_labels(name)
    clipdir = os.path.join(scratch, SHOW, name)
    shutil.rmtree(clipdir, ignore_errors=True)
    audio = {ep: wavfile.read(f"{WORK}/wav16/{ep}_ad.wav") for ep in eps}
    for label, items in (("narrator", nar), ("other", oth)):
        for ep, s in items:
            sr, x = audio[ep]
            a, b = s["start"], s["end"]
            if b - a < 1.0:  # pad short phrases to 1 s around their centre
                c = (a + b) / 2; a, b = max(0, c - 0.5), c + 0.5
            d = os.path.join(clipdir, ep, label); os.makedirs(d, exist_ok=True)
            wavfile.write(os.path.join(d, f"{ep}_{s['index']:04d}.wav"), sr, x[int(a * sr):int(b * sr)])
    outs = [os.path.join(clipdir, f"{ep}_w.json") for ep in eps]
    subprocess.run([f"{BIN}/voicemodel", clipdir, ",".join(outs), ",".join(f"{WORK}/wav16/{ep}_ad.wav" for ep in eps), *eps],
                   check=True, capture_output=True)
    for ep, o in zip(eps, outs):
        W = np.array(json.load(open(o))["windows"])
        c = (W[:, 0] + W[:, 1]) / 2
        for s in data[ep]:
            m = (c >= s["start"]) & (c <= s["end"])
            s[f"v_{name}"] = float(W[m, 2].mean()) if m.any() else float(W[np.argmin(abs(c - (s["start"] + s["end"]) / 2)), 2])
    return len(nar), len(oth)

import re
SCENE = re.compile(r"^(at|in|on|inside|outside|back at|back in|later|meanwhile|that night|the next (day|morning)|now)\b", re.I)

def scene_header(s):
    """Describer scene header: short, starts like 'At the restaurant.' or 'Later.'."""
    return len(s["text"].split()) <= 6 and bool(SCENE.match(s["text"].strip()))

def decide(s, v, rule):
    if rule == "none": return s["narration"]
    # rule names: app | veto0.05 | rescue | conf<T | conf<T+scene | app+scene
    m = re.match(r"conf<([0-9.]+)", rule)
    clear_at = float(m.group(1)) if m else 0.8
    veto = {"veto0.05": 0.05, "rescue": -1}.get(rule, 0.2)
    if s["narration"]:
        if "scene" in rule and scene_header(s): return True
        return v >= veto or s["conf"] >= clear_at
    return v > 0.7 and s["conf"] >= 0.8 and s["subtitleMatch"] < 0.3

def score(name, rule):
    tp = fp = fn = dk = dn = 0
    for ep in eps:
        for s in data[ep]:
            p = decide(s, s.get(f"v_{name}", 0), rule)
            tp += p and s["key"]; fp += p and not s["key"]; fn += s["key"] and not p
            if s["narration"] and not p: dk += s["key"]; dn += not s["key"]
    return f"precision {tp / max(1, tp + fp):5.1%}  recall {tp / max(1, tp + fn):5.1%}  dropped {dk + dn} ({dk} in answer key)"

print(f"{SHOW}: {len(eps)} episodes")
print(f"  {'pipeline only':32s} {score('current', 'none')}")
VARIANTS = os.environ.get("VARIANTS", "current,balanced,short,short-any").split(",")
RULES = os.environ.get("RULES", "app,veto0.05,rescue").split(",")
for name in VARIANTS:
    n, o = train_and_score(name)
    for rule in RULES:
        print(f"  {name + ' / ' + rule:32s} {score(name, rule)}   [train {n} narrator, {o} other]")

# LIST=<variant>/<rule> prints that setup's wrong-looking decisions.
if os.environ.get("LIST"):
    name, rule = os.environ["LIST"].split("/")
    if f"v_{name}" not in data[eps[0]][0]:
        train_and_score(name)
    print(f"\n{name} / {rule}: dropped phrases that are in the answer key")
    for ep in eps:
        for s in data[ep]:
            if s["narration"] and not decide(s, s[f"v_{name}"], rule) and s["key"]:
                print(f"  {ep} {s['start']:7.1f} v{s[f'v_{name}']:.2f} c{s['conf']:.2f} | {s['text'][:70]}")
    print(f"\n{name} / {rule}: kept or added phrases that are NOT in the answer key")
    for ep in eps:
        for s in data[ep]:
            if decide(s, s[f"v_{name}"], rule) and not s["key"]:
                print(f"  {ep} {s['start']:7.1f} v{s[f'v_{name}']:.2f} c{s['conf']:.2f} sub{s['subtitleMatch']:.2f} | {s['text'][:70]}")
