"""Grid over narrationWithVoice thresholds, word-level score on both shows combined."""
import json, re, itertools, sys
X = "work/voicexp"
sets = [("south-park-s28", sys.argv[1], [f"E0{i}" for i in range(1, 6)]),
        ("bobs-burgers-s15", sys.argv[2], [f"E{i:02d}" for i in range(1, 11)])]
def inside(t, clips, tol=0.15): return any(c["ad_start"] - tol <= t <= c["ad_end"] + tol for c in clips)
hdr = re.compile(r"^(at|in|on|inside|outside|back at|back in|later|meanwhile|that night|the next (day|morning)|now)\b", re.I)
data = []   # per show: list of (row, n_true_words, n_false_words)
for show, rdir, eps in sets:
    rows = []
    for ep in eps:
        en = json.load(open(f"output/{show}/{ep}/clips.json"))["clips"]; tx = json.load(open(f"output/{show}/{ep}/text_key.json"))["clips"]
        for s, r in zip(json.load(open(f"output/{show}/opensubs_dec05/{ep}_transcript.json")), json.load(open(f"{rdir}/{ep}_voice.json"))):
            t = f = 0
            for w in s["words"]:
                m = (w["start"] + w["end"]) / 2; a, b = inside(m, en), inside(m, tx)
                if a == b: t += a; f += not a
            rows.append((r, t, f))
    data.append((show, rows))
def decide(r, veto, rescue, clear_c, short, rconf=0.8, rsub=0.3):
    t = r["text"].strip(); c = r.get("confidence")
    clear = None if c is None else c >= clear_c
    if t.endswith(("?", "!", "...", "…")): return False
    if r["narrationBefore"]:
        if len(t.split()) <= 6 and hdr.search(t): return True
        if len(t.split()) <= 2 and r["voice"] < short: return False
        return r["voice"] >= veto or clear is True
    return r["voice"] > rescue and r["subtitleMatch"] < rsub and (c is None or c >= rconf)
def score(p):
    out = []
    for show, rows in data:
        tp = fp = fn = 0
        for r, t, f in rows:
            if decide(r, *p): tp += t; fp += f
            else: fn += t
        out.append((tp / (tp + fp), tp / (tp + fn), fp, fn))
    return out
base = (0.2, 0.7, 0.8, 0.5)
fmt = lambda s: " | ".join(f"P {p:.2%} R {r:.2%} (wrong {a}, missed {b})" for p, r, a, b in s)
print("current", base, fmt(score(base)))
res = []
for p in itertools.product((0.2,), (0.6, 0.7, 0.8, 0.9, 0.95), (0.8,), (0.5,), (0.4, 0.5, 0.6, 0.7, 0.8), (0.3, 0.4, 0.5, 0.6)):
    s = score(p); err = sum(a + b for _, _, a, b in s)
    res.append((err, p, s))
res.sort(key=lambda x: x[0])
for err, p, s in res[:15]: print(err, p, fmt(s))
