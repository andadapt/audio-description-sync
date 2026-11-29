"""Score the two automatic answer keys and the pipeline against hand labels from the
Narration Check page (https://claude.ai/artifact/9RqKXqPQ6hurZzPLUojjVN).

Two sources of answers:
  - the iPhone app's Tuning tab: `make results` copies Documents/labels.json to
    apps/ios/results/<show>/labels.json; clip records come from output/label_<batch>_items.json
  - the web page: export its database (ArtifactData list with out_dir), giving
    <export>/items/<id>.json and <export>/labels/<id>.json

A label counts as narration if it is "narrator" or "both"; "unsure" labels are skipped.
Each automatic key is judged on the same phrase (half-overlap rule, as tools/compare_keys.py).

usage: python tools/score_labels.py apps/ios/results/south-park-s28/labels.json   (from the app)
       python tools/score_labels.py EXPORT_DIR                                    (from the web page)
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
import glob, json, os, sys
from collections import Counter, defaultdict

exp = sys.argv[1]
if exp.endswith(".json"):   # the app's labels.json: {item id: {label, note, at, ...}}
    labels = json.load(open(exp))
    items = {it["id"]: it for p in glob.glob("output/label_*_items.json") for it in json.load(open(p))}
else:
    items = {os.path.basename(p)[:-5]: json.load(open(p)) for p in glob.glob(f"{exp}/items/*.json")}
    labels = {os.path.basename(p)[:-5]: json.load(open(p)) for p in glob.glob(f"{exp}/labels/*.json")}
for d in (items, labels):  # exports may wrap the body
    for k, v in list(d.items()):
        if "data" in v and isinstance(v["data"], dict): d[k] = v["data"]

def covered(it, clips):
    d = max(1e-3, it["end"] - it["start"])
    return sum(max(0, min(it["end"], c["ad_end"]) - max(it["start"], c["ad_start"])) for c in clips) / d >= 0.5

keys = {}
def key(show, ep, name):
    k = (show, ep, name)
    if k not in keys:
        f = "clips.json" if name == "energy" else "text_key.json"
        keys[k] = json.load(open(f"output/{show}/{ep}/{f}"))["clips"]
    return keys[k]

latest = {}
MAC_DIR = os.environ.get("MAC_DIR", "mac")
def current_pipeline(it):
    """The pipeline's decision now, from the latest Mac run (output/<show>/<MAC_DIR>/<ep>_voice.json),
    looked up by time (phrase numbers change when phrases are split): narration if flagged phrases
    cover at least half of the clip's phrase. Falls back to the decision saved with the clip."""
    k = (it["show"], it["episode"])
    if k not in latest:
        p = f"output/{it['show']}/{MAC_DIR}/{it['episode']}_voice.json"
        latest[k] = [s for s in json.load(open(p)) if s["narration"]] if os.path.exists(p) else None
    if latest[k] is None:
        return it["pipeline"]
    return covered(it, [{"ad_start": s["start"], "ad_end": s["end"]} for s in latest[k]])

rows = []
for iid, lab in labels.items():
    it = items.get(iid)
    if not it or lab.get("label") == "unsure":
        continue
    truth = lab["label"] in ("narrator", "both")
    rows.append(dict(it, truth=truth, label=lab["label"], pipeline_then=it["pipeline"], pipeline=current_pipeline(it),
                     energy=covered(it, key(it["show"], it["episode"], "energy")),
                     textk=covered(it, key(it["show"], it["episode"], "text"))))

print(f"{len(rows)} hand-labelled clips (of {len(items)}); labels: {dict(Counter(r['label'] for r in rows))}")
for show in sorted({r["show"] for r in rows}) + ["all"]:
    R = [r for r in rows if show in ("all", r["show"])]
    print(f"\n{show}: {len(R)} clips")
    for name, f in (("spectral (energy) key", "energy"), ("transcript key", "textk"),
                    ("pipeline when clips were cut", "pipeline_then"), ("pipeline now (latest Mac run)", "pipeline")):
        right = sum(r[f] == r["truth"] for r in R)
        print(f"  {name:30s} agrees with you on {right} of {len(R)} ({right / max(1, len(R)):.0%})")
    by = defaultdict(list)
    for r in R: by[r["category"]].append(r)
    for cat, L in sorted(by.items()):
        print(f"    {cat:20s} {len(L):3d} clips: you said narration in {sum(r['truth'] for r in L)}")
