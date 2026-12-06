"""Score Tuning-tab answers (hand checks of Library clips on the phone) per title.

Clips are a stratified sample (LabelStore.swift): played, skipped, skipped-in-subtitles, borderline.
Each answered clip stands for stratumSize / answered-in-its-stratum phrases, so precision and recall
are estimates for the whole title, not just the clips. "Narrator only" and "narrator and other voices"
count as narration in one estimate; the other leaves "both" out (a clip's padding can catch the
narrator next to a character line). "Not sure" answers are left out.

usage: python tools/score_tuning.py <folder with tuning_items.json and tuning_answers.json>
       (make results in apps/ios copies both into apps/ios/results/<SHOW>/)
"""
import json, sys, collections

d = sys.argv[1]
items = {i["id"]: i for i in json.load(open(f"{d}/tuning_items.json"))}
answers = json.load(open(f"{d}/tuning_answers.json"))

# One group per title and voice step (clips sampled before 2026-12-06 have no voiceMethod).
by_title = collections.defaultdict(list)
for cid, a in answers.items():
    it = items.get(cid)
    if it is None or a["label"] == "unsure":
        continue
    by_title[(it["showName"], it.get("voiceMethod") or "old voice step")].append((it, a["label"]))

def estimate(rows, both_is_narration):
    rows = [(it, l) for it, l in rows if both_is_narration is not None or l != "both"]
    n_in = collections.Counter(it["category"] for it, _ in rows)
    w = lambda it: it["stratumSize"] / n_in[it["category"]]
    t = lambda l: l == "narrator" or (l == "both" and both_is_narration)
    tp = sum(w(it) for it, l in rows if it["played"] and t(l))
    fp = sum(w(it) for it, l in rows if it["played"] and not t(l))
    fn = sum(w(it) for it, l in rows if not it["played"] and t(l))
    return tp / max(1e-9, tp + fp), tp / max(1e-9, tp + fn), len(rows)

for (title, method), rows in by_title.items():
    n_in = collections.Counter(it["category"] for it, _ in rows)
    both = sum(l == "both" for _, l in rows)
    print(f"{title} ({method}): {len(rows)} clips answered ({', '.join(f'{k} {v}' for k, v in sorted(n_in.items()))}), {both} answered both")
    p, r, n = estimate(rows, None)
    print(f"  leaving out 'both' answers ({n} clips): estimated precision {p:.1%}, recall {r:.1%}")
    p, r, n = estimate(rows, True)
    print(f"  counting 'both' as narration:           estimated precision {p:.1%}, recall {r:.1%}")
    for it, l in rows:
        if l == "both" or it["played"] != (l == "narrator"):
            kind = ("played" if it["played"] else "skipped") + f", you said {l}"
            print(f"    {kind:28s} {it['episode']} {it['start']:7.1f} voice {it['voice'] if it['voice'] is not None else -1:.2f} | {it['text'][:70]}")
