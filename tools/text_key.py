"""Transcript-comparison answer key: narration = words in the AD mix that the clean
programme audio (the video) doesn't have at the same moment.

Independent of the spectral-subtraction key (tools/extract.py) and of subtitles. Needs the
video and the time map. Both transcripts come from Apple's SpeechTranscriber (work/bin/adlab).

  1. Transcribe work/<show>/wav16/<ep>_ad.wav and <ep>_orig.wav (cached in work/<show>/apple/).
  2. Map AD word times onto the video timeline (time map), align the two word sequences
     (difflib), and accept a match only if the times agree within MAX_DT seconds.
  3. Unmatched AD words, grouped into runs (gap < GAP s), are narration. Runs whose mean
     recogniser confidence is below MIN_CONF, or with fewer than MIN_WORDS words, are dropped
     (garbled music, noise, and single words the two transcripts happen to disagree on).

usage: SHOW=<show> python tools/text_key.py E01 E02 ...
writes output/<show>/<ep>/text_key.json: {"clips": [{"ad_start", "ad_end", "text", "confidence"}]}
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, OUT, BIN  # noqa: E402
import difflib, json, os, re, subprocess, sys
import json as _json
from timemap import orig_time  # noqa: E402
import numpy as np

MAX_DT, GAP, MIN_CONF, MIN_WORDS = 1.5, 1.0, 0.6, 2
NUM = "zero one two three four five six seven eight nine ten eleven twelve".split()
EXPAND = {"wanna": ["want", "to"], "gonna": ["going", "to"], "gotta": ["got", "to"], "kinda": ["kind", "of"],
          "outta": ["out", "of"], "lemme": ["let", "me"], "gimme": ["give", "me"], "ok": ["okay"],
          "mr": ["mister"], "mrs": ["missus"]}

def norm(w):
    out = []
    for part in re.split(r"[-—–/]", w.lower()):
        n = re.sub(r"[^a-z0-9]", "", part)
        if not n: continue
        out.extend([NUM[int(n)]] if n.isdigit() and int(n) < len(NUM) else EXPAND.get(n, [n]))
    return out

def words(kind, ep):
    path = f"{WORK}/apple/{ep}_{kind}_transcript.json"
    if not os.path.exists(path):
        subprocess.run([f"{BIN}/adlab", "transcribe", f"{WORK}/wav16/{ep}_{kind}.wav", path], check=True, capture_output=True)
    out = []
    for seg in _json.load(open(path)):
        for w in seg["words"]:
            for tok in norm(w["text"]):
                out.append({"tok": tok, "start": w["start"], "end": w["end"], "text": w["text"],
                            "conf": w.get("confidence") if w.get("confidence") is not None else 1.0})
    return out

def build(ep):
    tm = _json.load(open(f"{WORK}/timemap/{ep}.json"))
    ad, og = words("ad", ep), words("orig", ep)
    mapped = orig_time(tm, np.array([w["start"] for w in ad]))
    ids = {}
    a = [ids.setdefault(w["tok"], len(ids)) for w in ad]
    b = [ids.setdefault(w["tok"], len(ids)) for w in og]
    matched = [False] * len(ad)
    for blk in difflib.SequenceMatcher(None, a, b, autojunk=False).get_matching_blocks():
        for k in range(blk.size):
            i, j = blk.a + k, blk.b + k
            if abs(mapped[i] - og[j]["start"]) <= MAX_DT:
                matched[i] = True
    clips, run = [], []
    def flush():
        if run:
            conf = float(np.mean([w["conf"] for w in run]))
            if conf >= MIN_CONF and len(run) >= MIN_WORDS:
                clips.append({"ad_start": run[0]["start"], "ad_end": run[-1]["end"],
                              "text": " ".join(dict.fromkeys(w["text"] for w in run)), "confidence": round(conf, 3)})
    for w, m in zip(ad, matched):
        if m:
            flush(); run = []
        elif run and w["start"] - run[-1]["end"] > GAP:
            flush(); run = [w]
        else:
            run.append(w)
    flush()
    os.makedirs(f"{OUT}/{ep}", exist_ok=True)
    _json.dump({"episode": ep, "method": "transcript comparison (AD mix vs video audio)",
                "timeline": "AD mix (seconds)", "clips": clips}, open(f"{OUT}/{ep}/text_key.json", "w"), indent=1)
    return len(ad), sum(matched), clips

for ep in sys.argv[1:]:
    n, m, clips = build(ep)
    print(f"{ep}: {n} AD words, {m} found in the video transcript ({m / n:.0%}), "
          f"{len(clips)} narration runs, {sum(c['ad_end'] - c['ad_start'] for c in clips):.0f} s")
