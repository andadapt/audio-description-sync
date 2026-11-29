"""Pick phrases for hand-checking (the Narration Check page) and cut their audio.

Categories, from comparing the two answer keys and the pipeline (see tools/compare_keys.py):
  energy-only-subs    only the spectral key says narration; words are in the subtitles
  energy-only-nosubs  only the spectral key says narration; words not in the subtitles
  text-only           only the transcript key says narration
  pipeline-miss       both keys say narration, the pipeline says no
  pipeline-extra      the pipeline says narration, both keys say no
The page never shows the category, so it can't bias the answer.

usage: SHOW=<show> RESULTS_DIR=<dir with <ep>_voice.json> python tools/label_clips.py BATCH N_PER_CATEGORY E01 E02 ...
writes output/<show>/label/<BATCH>/<item id>.mp4 (AAC audio in MP4, which the page's asset store accepts) and items.json (one record per clip, ready for the page's db)
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import MEDIA, OUT, RESULTS, SHOW  # noqa: E402
import json, os, random, subprocess, sys

SHOW_NAMES = {"south-park-s28": "South Park, season 28", "bobs-burgers-s15": "Bob's Burgers, season 15"}
PAD = 0.75  # seconds of audio either side of the phrase

batch, per = sys.argv[1], int(sys.argv[2])
eps = sys.argv[3:]

def covered(s, clips):
    d = max(1e-3, s["end"] - s["start"])
    return sum(max(0, min(s["end"], c["ad_end"]) - max(s["start"], c["ad_start"])) for c in clips) / d >= 0.5

pools = {k: [] for k in ("energy-only-subs", "energy-only-nosubs", "text-only", "pipeline-miss", "pipeline-extra")}
for ep in eps:
    energy = json.load(open(f"{OUT}/{ep}/clips.json"))["clips"]
    text = json.load(open(f"{OUT}/{ep}/text_key.json"))["clips"]
    for s in json.load(open(f"{RESULTS}/{ep}_voice.json")):
        if s["end"] - s["start"] < 0.3:
            continue
        e, t, p = covered(s, energy), covered(s, text), s["narration"]
        s = dict(s, ep=ep)
        if e and not t:
            pools["energy-only-subs" if s["subtitleMatch"] >= 0.8 else "energy-only-nosubs"].append(s)
        elif t and not e:
            pools["text-only"].append(s)
        elif e and t and not p:
            pools["pipeline-miss"].append(s)
        elif not e and not t and p:
            pools["pipeline-extra"].append(s)

rng = random.Random(f"{SHOW}-{batch}")
outdir = f"{OUT}/label/{batch}"
os.makedirs(outdir, exist_ok=True)
items = []
for cat, pool in pools.items():
    for s in rng.sample(pool, min(per, len(pool))):
        iid = f"{SHOW}__{s['ep']}__{s['index']:04d}"
        a = max(0, s["start"] - PAD)
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-ss", f"{a:.2f}", "-t", f"{s['end'] + PAD - a:.2f}",
                        "-i", f"{MEDIA}/ad/{s['ep']}.mp3", "-ac", "1", "-ar", "44100", "-c:a", "aac", "-b:a", "96k",
                        f"{outdir}/{iid}.mp4"], check=True)
        items.append({"id": iid, "show": SHOW, "showName": SHOW_NAMES.get(SHOW, SHOW), "episode": s["ep"],
                      "index": s["index"], "start": round(s["start"], 2), "end": round(s["end"], 2),
                      "clipStart": round(a, 2), "text": s["text"], "category": cat, "batch": batch,
                      "pipeline": s["narration"], "subtitleMatch": round(s["subtitleMatch"], 2)})
rng.shuffle(items)
for k, it in enumerate(items):
    it["order"] = k
json.dump(items, open(f"{outdir}/items.json", "w"), indent=1)
print(f"{SHOW} batch {batch}: " + ", ".join(f"{k} {min(per, len(v))} of {len(v)}" for k, v in pools.items())
      + f" -> {len(items)} clips in {outdir}")
