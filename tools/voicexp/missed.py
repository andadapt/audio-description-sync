import json, sys
show, rdir, tdir = sys.argv[1:4]; eps = sys.argv[4:]
def inside(t, clips, tol=0.15): return any(c["ad_start"] - tol <= t <= c["ad_end"] + tol for c in clips)
for ep in eps:
    en = json.load(open(f"output/{show}/{ep}/clips.json"))["clips"]; tx = json.load(open(f"output/{show}/{ep}/text_key.json"))["clips"]
    for s, r in zip(json.load(open(f"{tdir}/{ep}_transcript.json")), json.load(open(f"{rdir}/{ep}_voice.json"))):
        ag = [inside((w["start"]+w["end"])/2, en) for w in s["words"] if inside((w["start"]+w["end"])/2, en) == inside((w["start"]+w["end"])/2, tx)]
        n = sum(ag) if not r["narration"] else sum(not x for x in ag)
        if n:
            c = r.get("confidence") or -1
            print(f"{'MISS' if not r['narration'] else 'WRONG'} {n:2d}w {ep} {r['start']:7.1f} sub={r['subtitleMatch']:.2f} model={r['modelLabel'][:9]:9s} before={int(r['narrationBefore'])} voice={r['voice']:.2f} conf={c:.2f} | {r['text'][:70]}")
