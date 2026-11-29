"""Compare the two answer keys per phrase, and score the pipeline against each.

  energy key: output/<show>/<ep>/clips.json      (spectral subtraction, tools/extract.py)
  text key:   output/<show>/<ep>/text_key.json   (transcript comparison, tools/text_key.py)
A phrase counts as narration in a key if at least half of it overlaps that key's clips.

usage: SHOW=<show> RESULTS_DIR=<dir with <ep>_voice.json> python tools/compare_keys.py E01 E02 ...
writes output/<show>/disputed.json: phrases where the keys disagree (for hand-checking)
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import OUT, RESULTS, SHOW  # noqa: E402
import json, sys

def covered(s, clips):
    d = max(1e-3, s["end"] - s["start"])
    return sum(max(0, min(s["end"], c["ad_end"]) - max(s["start"], c["ad_start"])) for c in clips) / d >= 0.5

def pr(rows, pred, truth):
    tp = sum(pred(r) and truth(r) for r in rows); fp = sum(pred(r) and not truth(r) for r in rows)
    fn = sum(truth(r) and not pred(r) for r in rows)
    return f"precision {tp / max(1, tp + fp):5.1%}  recall {tp / max(1, tp + fn):5.1%}"

def pr_time(rows, pred, truth):
    """Duration-weighted: seconds of phrases, so results stay comparable when phrases are split."""
    d = lambda r: r["end"] - r["start"]
    tp = sum(d(r) for r in rows if pred(r) and truth(r)); fp = sum(d(r) for r in rows if pred(r) and not truth(r))
    fn = sum(d(r) for r in rows if truth(r) and not pred(r))
    return f"precision {tp / max(1e-9, tp + fp):5.1%}  recall {tp / max(1e-9, tp + fn):5.1%}"

rows, disputed = [], []
for ep in sys.argv[1:]:
    energy = json.load(open(f"{OUT}/{ep}/clips.json"))["clips"]
    text = json.load(open(f"{OUT}/{ep}/text_key.json"))["clips"]
    for s in json.load(open(f"{RESULTS}/{ep}_voice.json")):
        r = dict(s, ep=ep, energy=covered(s, energy), textk=covered(s, text))
        rows.append(r)
        if r["energy"] != r["textk"]:
            disputed.append({k: r[k] for k in ("ep", "index", "start", "end", "text", "energy", "textk", "narration", "subtitleMatch")})

both = sum(r["energy"] and r["textk"] for r in rows); neither = sum(not r["energy"] and not r["textk"] for r in rows)
eo = sum(r["energy"] and not r["textk"] for r in rows); to = sum(r["textk"] and not r["energy"] for r in rows)
print(f"{SHOW}: {len(rows)} phrases in {len(sys.argv) - 1} episodes")
print(f"  both keys say narration {both}, neither {neither}; energy key only {eo}, text key only {to}"
      f"  -> {eo + to} disputed ({(eo + to) / len(rows):.1%} of phrases)")
eo_sub = sum(r["energy"] and not r["textk"] and r["subtitleMatch"] >= 0.8 for r in rows)
print(f"  of the energy-only phrases, {eo_sub} are fully in the subtitles (likely dialogue)")
agreed = [r for r in rows if r["energy"] == r["textk"]]
for name, pred in (("pipeline (subtitles then model)", lambda r: r["narrationBefore"]), ("plus voice clue", lambda r: r["narration"])):
    print(f"  {name:32s} vs energy key: {pr(rows, pred, lambda r: r['energy'])} | vs text key: {pr(rows, pred, lambda r: r['textk'])}"
          f" | vs agreed phrases only: {pr(agreed, pred, lambda r: r['energy'])}")
    print(f"  {'':32s} by time, agreed phrases only: {pr_time(agreed, pred, lambda r: r['energy'])}")
json.dump(disputed, open(f"{OUT}/disputed.json", "w"), indent=1)
