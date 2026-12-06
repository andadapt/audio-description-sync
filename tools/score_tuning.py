"""Score Tuning-tab answers (hand checks of Library clips on the phone) per title.

Clips are a stratified sample (LabelStore.swift): played, skipped, skipped-in-subtitles, borderline.
Each answered clip stands for stratumSize / answered-in-its-stratum phrases, so precision and recall
are estimates for the whole title, not just the clips. "Narrator only" and "narrator and other voices"
count as narration; "not sure" answers are left out.

usage: python tools/score_tuning.py <folder with tuning_items.json and tuning_answers.json>
       (make results in apps/ios copies both into apps/ios/results/<SHOW>/)
"""
import json, sys, collections

d = sys.argv[1]
items = {i["id"]: i for i in json.load(open(f"{d}/tuning_items.json"))}
answers = json.load(open(f"{d}/tuning_answers.json"))

by_title = collections.defaultdict(list)
for cid, a in answers.items():
    it = items.get(cid)
    if it is None or a["label"] == "unsure":
        continue
    by_title[it["showName"]].append((it, a["label"] in ("narrator", "both")))

for title, rows in by_title.items():
    n_in = collections.Counter(it["category"] for it, _ in rows)
    w = lambda it: it["stratumSize"] / n_in[it["category"]]
    tp = sum(w(it) for it, t in rows if it["played"] and t)
    fp = sum(w(it) for it, t in rows if it["played"] and not t)
    fn = sum(w(it) for it, t in rows if not it["played"] and t)
    print(f"{title}: {len(rows)} clips answered ({', '.join(f'{k} {v}' for k, v in sorted(n_in.items()))})")
    print(f"  estimated precision {tp / max(1e-9, tp + fp):.1%}, recall {tp / max(1e-9, tp + fn):.1%}")
    for it, t in rows:
        if it["played"] != t:
            kind = "played, not narration" if it["played"] else "narration, not played"
            print(f"    {kind:22s} {it['episode']} {it['start']:7.1f} voice {it['voice'] if it['voice'] is not None else -1:.2f} | {it['text'][:70]}")
