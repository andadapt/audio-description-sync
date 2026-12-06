import json, re, sys
pat = re.compile(r"\b(directed by|written by|produced by|executive producers?|co-?producers?|producers?|created by|developed by|starring|music by|story by|edited by|casting by|animation (by|directors?)|supervising director|voices? by|a .{1,40} production|audio description (by|provided)|described by|description by|narrated by)\b", re.I)
for show, n in (("south-park-s28", 5), ("bobs-burgers-s15", 10)):
    tot = 0
    for i in range(1, n + 1):
        ep = f"E{i:02d}"
        rows = json.load(open(f"output/{show}/opensubs_dec05/{ep}_pipeline.json"))
        end = rows[-1]["end"]
        hits = [r for r in rows if r["subtitleMatch"] < 0.3 and pat.search(r["text"])]
        secs = sum(r["end"] - r["start"] for r in hits); tot += secs
        print(show, ep, f"{len(hits)} lines {secs:.1f}s", [f"{r['start']:.0f}/{end:.0f}: {r['text'][:60]}" for r in hits])
        tail = [r for r in rows if r["start"] > end - 60]
        print("   last 60s:", " | ".join(f"{r['text'][:40]} (sub {r['subtitleMatch']:.1f})" for r in tail)[:600])
    print(show, f"TOTAL {tot:.1f}s")
