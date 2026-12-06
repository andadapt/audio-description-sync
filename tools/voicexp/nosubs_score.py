"""Word-level score of no-subtitle runs under several decision rules. usage: nosubs_score.py <show> <transcript dir> <dir>... eps after --"""
import json, sys
i = sys.argv.index("--"); show, tdir, dirs, eps = sys.argv[1], sys.argv[2], sys.argv[3:i], sys.argv[i+1:]
def inside(t, clips, tol=0.15): return any(c["ad_start"] - tol <= t <= c["ad_end"] + tol for c in clips)
keys = {}
for ep in eps:
    en = json.load(open(f"output/{show}/{ep}/clips.json"))["clips"]; tx = json.load(open(f"output/{show}/{ep}/text_key.json"))["clips"]
    out = []
    for s in json.load(open(f"{tdir}/{ep}_transcript.json")):
        t = f = 0
        for w in s["words"]:
            m = (w["start"] + w["end"]) / 2; a, b = inside(m, en), inside(m, tx)
            if a == b: t += a; f += not a
        out.append((t, f))
    keys[ep] = out
def end_q(r): return r["text"].strip().endswith(("?", "!", "...", "…"))
rules = {
  "app rule (narrationWithVoice)": lambda r: r["narration"],
  "model says narration, voice > 0.5": lambda r: r["modelLabel"] == "narration" and r["voice"] > 0.5 and not end_q(r),
  "model says narration, voice > 0.7": lambda r: r["modelLabel"] == "narration" and r["voice"] > 0.7 and not end_q(r),
  "voice > 0.5 alone": lambda r: r["voice"] > 0.5 and not end_q(r),
  "model AND voice > 0.5, or voice > 0.9 and clear": lambda r: not end_q(r) and ((r["modelLabel"] == "narration" and r["voice"] > 0.5) or (r["voice"] > 0.9 and (r.get("confidence") or 0) >= 0.8)),
}
for d in dirs:
    print(d.rsplit("/", 1)[-1])
    for name, rule in rules.items():
        tp = fp = fn = 0
        for ep in eps:
            for r, (t, f) in zip(json.load(open(f"{d}/{ep}_voice.json")), keys[ep]):
                if rule(r): tp += t; fp += f
                else: fn += t
        print(f"   {name:50s} precision {tp/max(1,tp+fp):6.2%} recall {tp/max(1,tp+fn):6.2%} (wrong {fp}, missed {fn})")
