"""SubDL as a second subtitle source: Mac-only test (not in the phone app).

SubDL (subdl.com) has a free API that needs an API key from a SubDL account. The key is read from
work/subdl_key.txt (git-ignored). Searching uses the key; files come from dl.subdl.com as zips.

usage: python tools/subdl_test.py fetch   <show>   every English version, per episode, into work/<show>/subdl/<ep>/
       python tools/subdl_test.py score   <show>   subtitle match of each version (and the OpenSubtitles one in use)
       python tools/subdl_test.py prepare <show> [first|best]
                                                   work/<show>/subdl_media/ (ad/ linked, subs/ = SubDL pick) for
                                                   `work/bin/adlab season`, then score with tools/compare_keys.py
The match score is the one the phone shows (Library.subtitleMatch): of the words heard in the AD mix
(output/<show>/mac/<ep>_pipeline.json), the share found in the subtitles, in runs of 2+ words.
"""
import difflib, io, json, os, re, sys, time, urllib.parse, urllib.request, zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SHOWS = {  # search terms for SubDL
    "south-park-s28": {"imdb_id": "tt0121955", "season": 28},
    "bobs-burgers-s15": {"imdb_id": "tt1561755", "season": 15},   # SubDL had no English S15 on 2026-12-05
}
API = "https://api.subdl.com/api/v1/subtitles"
UA = "ADSync-test v0.1"

def key():
    p = f"{ROOT}/work/subdl_key.txt"
    if not os.path.exists(p): sys.exit(f"No SubDL API key: put it in {p}")
    return open(p).read().strip()

def get(url, params=None):
    if params: url += "?" + urllib.parse.urlencode(params)
    for attempt in range(3):
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": UA}), timeout=30) as r:
                return r.read()
        except urllib.error.HTTPError as e:
            if e.code == 429 and attempt < 2: time.sleep(3); continue
            body = e.read()[:300].decode(errors="replace")
            raise SystemExit(f"HTTP {e.code} from {url.split('?')[0]}: {body}")
    raise SystemExit("too many retries")

def episodes(show):
    return sorted(f[:3] for f in os.listdir(f"{ROOT}/media/{show}/ad") if f.endswith(".mp3"))

# ---- fetch -----------------------------------------------------------------------------------

def srt_from(data, season, ep):
    """The episode's .srt from a download: a zip (maybe a season pack) or a bare file."""
    if not data.startswith(b"PK"): return data
    z = zipfile.ZipFile(io.BytesIO(data))
    names = [n for n in z.namelist() if n.lower().endswith(".srt")]
    tag = re.compile(rf"s0*{season}\s*[ex]0*{ep}(?!\d)|\b0*{season}x0*{ep}(?!\d)", re.I)
    pick = [n for n in names if tag.search(os.path.basename(n))] or (names if len(names) == 1 else [])
    return z.read(pick[0]) if pick else None

def fetch(show):
    k, cfg = key(), SHOWS[show]
    for ep in episodes(show):
        n = int(ep[1:])
        out = f"{ROOT}/work/{show}/subdl/{ep}"
        if os.path.exists(f"{out}/index.json"): print(ep, "already fetched"); continue
        os.makedirs(out, exist_ok=True)
        j = json.loads(get(API, {"api_key": k, "imdb_id": cfg["imdb_id"], "type": "tv", "season_number": cfg["season"],
                                 "episode_number": n, "languages": "EN", "subs_per_page": 30, "releases": 1, "comment": 1,
                                 "unpack": 1, "client": "custom_integration"}))
        if not j.get("status"): print(ep, "search failed:", j.get("error") or j.get("message")); continue
        items, index = j.get("subtitles", []), []
        print(f"{ep}: {len(items)} versions ({', '.join(r.get('name', '?') for r in j.get('results', [])[:1])})")
        for i, it in enumerate(items):
            time.sleep(0.5)
            # A season pack: take this episode's own file from it (unpack=1 lists them), not the zip.
            part = next((u for u in it.get("unpack_files") or [] if u.get("episode") == n and u.get("format", "srt") == "srt"), None)
            if it.get("full_season") and part:
                srt = get("https://dl.subdl.com" + part["url"])
                srt = srt_from(srt, cfg["season"], n)
            elif it.get("full_season"):
                srt = None
            else:
                srt = srt_from(get("https://dl.subdl.com" + it["url"]), cfg["season"], n)
            row = {"n": i, "release": it.get("release_name"), "author": it.get("author"), "hi": it.get("hi"),
                   "full_season": it.get("full_season"), "episode_from": it.get("episode_from"),
                   "episode_end": it.get("episode_end"), "url": it["url"], "comment": it.get("comment"), "file": None}
            if srt:
                row["file"] = f"{i:02d}.srt"
                open(f"{out}/{row['file']}", "wb").write(srt)
            index.append(row)
            print(f"   {i:2d} {'HI ' if it.get('hi') else '   '}{'pack ' if it.get('full_season') else ''}{it.get('release_name')}"
                  f"{'' if srt else '  (no srt for this episode)'}")
        json.dump(index, open(f"{out}/index.json", "w"), indent=1)

# ---- score (Python port of Shared/Subtitles.swift, checked equal to the phone's stored scores) --

NUMS = "zero one two three four five six seven eight nine ten eleven twelve".split()
EXP = {"wanna": ["want", "to"], "gonna": ["going", "to"], "gotta": ["got", "to"], "kinda": ["kind", "of"],
       "outta": ["out", "of"], "lemme": ["let", "me"], "gimme": ["give", "me"], "ok": ["okay"],
       "mr": ["mister"], "mrs": ["missus"]}

def norm(w):
    out = []
    for part in re.split(r"[-—–/]", w.lower()):
        n = re.sub(r"[^a-z0-9]", "", part)
        if not n: continue
        out += [NUMS[int(n)]] if n.isdigit() and int(n) < len(NUMS) else EXP.get(n, [n])
    return out

def srt_tokens(t):
    out = []
    for b in t.replace("\r", "").split("\n\n"):
        ls = b.split("\n"); idx = [i for i, l in enumerate(ls) if "-->" in l]
        if not idx: continue
        c = "\n".join(ls[idx[0] + 1:])
        for p in [r"<[^>]+>", r"\{[^}]*\}", r"\[.*?\]", r"\(.*?\)", "♪"]: c = re.sub(p, " ", c, flags=re.S)
        for w in c.split(): out += norm(w)
    return out

def match(words, srt):
    b = srt_tokens(srt)
    if not b: return 0.0
    m = sum(x.size for x in difflib.SequenceMatcher(None, words, b, autojunk=False).get_matching_blocks() if x.size >= 2)
    return m / len(words)

def read(p):
    raw = open(p, "rb").read()
    for enc in ("utf-8-sig", "cp1252", "latin-1"):
        try: return raw.decode(enc)
        except UnicodeDecodeError: pass

def fit(s): return "good" if s >= 0.55 else "partial" if s >= 0.25 else "POOR"

def score(show):
    summary = []
    for ep in episodes(show):
        phr = json.load(open(f"{ROOT}/output/{show}/mac/{ep}_pipeline.json"))
        words = [t for p in phr for w in p["text"].split() for t in norm(w)]
        cur = match(words, read(f"{ROOT}/media/{show}/subs/{ep}.srt"))
        d = f"{ROOT}/work/{show}/subdl/{ep}"
        index = json.load(open(f"{d}/index.json")) if os.path.exists(f"{d}/index.json") else []
        rows = [(r, match(words, read(f"{d}/{r['file']}"))) for r in index if r["file"]]
        print(f"{ep}: OpenSubtitles (in use) {cur:.2f} {fit(cur)}; SubDL {len(rows)} usable of {len(index)}")
        for r, s in rows:
            print(f"   {r['n']:2d} {s:.2f} {fit(s):7s} {'HI ' if r['hi'] else '   '}{r['release']}")
        if rows:
            summary.append((ep, cur, rows[0][1], max(s for _, s in rows), min(s for _, s in rows), len(rows)))
    print("\nepisode  OpenSubtitles  SubDL first  SubDL best  SubDL worst  versions")
    for ep, cur, first, best, worst, n in summary:
        print(f"{ep}      {cur:.2f}           {first:.2f}         {best:.2f}        {worst:.2f}         {n}")

# ---- prepare a media folder for adlab season ---------------------------------------------------

def prepare(show, how="first"):
    dst = f"{ROOT}/work/{show}/subdl_media"
    os.makedirs(f"{dst}/subs", exist_ok=True)
    if not os.path.exists(f"{dst}/ad"): os.symlink(f"{ROOT}/media/{show}/ad", f"{dst}/ad")
    for ep in episodes(show):
        d = f"{ROOT}/work/{show}/subdl/{ep}"
        index = [r for r in json.load(open(f"{d}/index.json")) if r["file"]]
        if not index: print(ep, "no SubDL subtitles: left out"); continue
        if how == "best":
            phr = json.load(open(f"{ROOT}/output/{show}/mac/{ep}_pipeline.json"))
            words = [t for p in phr for w in p["text"].split() for t in norm(w)]
            r = max(index, key=lambda r: match(words, read(f"{d}/{r['file']}")))
        else:
            r = index[0]
        open(f"{dst}/subs/{ep}.srt", "w").write(read(f"{d}/{r['file']}"))
        print(f"{ep}: {r['release']}")
    print(f"next: work/bin/adlab season {dst} output/{show}/subdl_{how}")

if __name__ == "__main__":
    cmd, show = sys.argv[1], sys.argv[2]
    if show not in SHOWS: sys.exit(f"show must be one of {', '.join(SHOWS)}")
    {"fetch": lambda: fetch(show), "score": lambda: score(show),
     "prepare": lambda: prepare(show, sys.argv[3] if len(sys.argv) > 3 else "first")}[cmd]()
