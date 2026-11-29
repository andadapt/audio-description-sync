"""Score a sync log against a session's ground truth (tools/tv_session.py).

Log events (from `adlab synctest` or the phone's Sync tab) carry `wall` times. For a Mac replay
wall = session time. For a live run, pass --play-start (the wall-clock time the session started
playing, written by tools/tv_play.py) so wall times can be turned into session times.

Reports per part: time to a correct lock or track (episode right, position within TOL s), the
tracking error while following, wrong positions, and for pauses and ad breaks how long until the
engine let go.

usage: python tools/sync_report.py SESSION_DIR LOG.json [--play-start EPOCH] [--latency S]
"""
import argparse, json
import numpy as np

TOL = 0.5
ap = argparse.ArgumentParser()
ap.add_argument("session"); ap.add_argument("log")
ap.add_argument("--play-start", type=float, default=0.0)
ap.add_argument("--latency", type=float, default=0.0, help="audio path delay to subtract (speaker to mic), seconds")
a = ap.parse_args()
truth = json.load(open(f"{a.session}/truth.json"))
events = json.load(open(a.log))

import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from paths import WORK  # noqa: E402
_tm = {}
def ad_pos(ep, video_t):
    """Video time -> AD-track time through the episode's time map (AD tracks can be cut by a second
    or so at ad-break points, so a constant offset is only right within one segment)."""
    if ep not in _tm:
        _tm[ep] = json.load(open(f"{WORK}/timemap/{ep}.json"))["segments"]
    segs = _tm[ep]
    best = None
    for sg in segs:
        x = (video_t - sg["a"]) / (1 + sg["b"])
        if sg["start"] - 0.5 <= x <= sg["end"] + 0.5:
            return x
        best = x
    return best

def true_at(t):
    for p in truth["parts"]:
        if p["session_start"] <= t < p["session_end"]:
            if not p["episode"]:
                return p, None
            if p.get("video_start") is not None:
                return p, ad_pos(p["episode"], p["video_start"] + (t - p["session_start"]))
            return p, p["ad_start"] + (t - p["session_start"])
    return None, None

# Line the clocks up with the sync beeps when the log has them: each detected beep's wall time minus
# its session time gives the offset; take the one most beeps agree on. This removes playback start
# delay, clock difference and the speaker-to-mic path in one go.
offset, how = a.play_start + a.latency, "play start" if a.play_start else "wall time = session time"
chirps = sorted(e["wall"] for e in events if e["kind"] == "chirp")
if chirps and truth.get("chirp_times"):
    cands = [w - ct for w in chirps for ct in truth["chirp_times"]]
    best = max(cands, key=lambda o: sum(any(abs(w - ct - o) < 0.05 for ct in truth["chirp_times"]) for w in chirps))
    agree = [w - ct - best for w in chirps for ct in truth["chirp_times"] if abs(w - ct - best) < 0.05]
    if len(agree) >= 2:
        offset = best + float(np.median(agree)); how = f"sync beeps ({len(agree)} of {len(chirps)} detected agree, spread {np.ptp(agree) * 1000:.0f} ms)"
        if a.play_start:
            how += f"; beeps arrived {(offset - a.play_start) * 1000:.0f} ms after play start"

rows = []
plays = []
for e in events:
    if e["kind"] == "chirp":
        continue
    if e["kind"] == "play":   # narration clip: wall = when it should be heard, position = clip start
        plays.append((e["wall"] - offset, e))
        continue
    t = e["wall"] - offset
    p, pos = true_at(t)
    rows.append((t, e, p, pos))

print(f"{truth['show']}, mic noise {truth['mic_snr_db']} dB below TV, {len(events)} events; clocks aligned by {how}")
errs, wrong = [], []
for p in truth["parts"]:
    R = [(t, e, pos) for t, e, pp, pos in rows if pp is p]
    label = f"{p['session_start']:6.1f}-{p['session_end']:6.1f} {p['kind']:5s} {p['episode'] or ''}"
    if p["episode"]:
        claim = lambda e: e.get("confident", (e["kind"] == "track" and e["state"] == "locked") or e["kind"] == "lock") and e["kind"] in ("lock", "track", "coast")
        good = [(t, e) for t, e, pos in R if claim(e)
                if e.get("episode") == p["episode"] and e.get("position") is not None and abs(e["position"] - pos) <= TOL]
        for t, e, pos in R:
            # Only confident claims count: a lock, or a successful tracking check (state "locked").
            if e.get("position") is not None and claim(e):
                if e.get("episode") == p["episode"]:
                    errs.append(e["position"] - pos)
                    if abs(e["position"] - pos) > TOL: wrong.append((t, e, pos))
                else:
                    wrong.append((t, e, pos))
        first = good[0][0] - p["session_start"] if good else None
        print(f"  {label}: " + (f"correct after {first:4.1f} s" if first is not None else "NEVER correct"))
    else:
        lost = [t for t, e, pos in R if e["kind"] == "lost"]
        locks = [t for t, e, pos in R if e["kind"] == "lock"]
        claims = [t for t, e, pos in R if e.get("confident") and e["kind"] in ("lock", "track", "coast")]
        msg = f"let go after {lost[0] - p['session_start']:4.1f} s" if lost else "never let go"
        if locks: msg += f", FALSE LOCK at {locks[0] - p['session_start']:.1f} s"
        if claims: msg += f", still claiming a position for {claims[-1] - p['session_start']:.1f} s"
        print(f"  {label}: {msg}")
# Dropouts: confident following interrupted during watching (narration would pause).
drops = 0
for p in truth["parts"]:
    if not p["episode"]: continue
    R = [(t, e) for t, e, pp, pos in rows if pp is p and e["kind"] in ("lock", "track", "coast", "lost")]
    seen_conf = False
    for t, e in R:
        if e.get("confident"): seen_conf = True
        elif seen_conf and t - p["session_start"] > 8:
            drops += 1; seen_conf = False
print(f"dropouts while watching (confident following interrupted, after the first 8 s of a part): {drops}")
if errs:
    ae = np.abs(errs)
    print(f"tracking error (correct episode): median {np.median(ae) * 1000:.0f} ms, 95th percentile {np.percentile(ae, 95) * 1000:.0f} ms, n={len(ae)}")
print(f"wrong positions or episodes: {len(wrong)}")
for t, e, pos in wrong[:10]:
    print(f"   at {t:6.1f} s: said {e.get('episode')} {e.get('position'):.2f}, truth {pos if pos is None else round(pos, 2)}")

# Narration timing: for each clip, where was the TV (truth) at the moment the clip was due to be heard?
if plays:
    good, bad = [], []
    for t, e in plays:
        p, pos = true_at(t)
        if p and p["episode"] == e["episode"] and pos is not None and abs(pos - e["position"]) < 2:
            good.append(pos - e["position"])
        else:
            bad.append((t, e, p))
    print(f"narration clips scheduled: {len(plays)}; on the right programme {len(good)}, wrong or during a pause/ad {len(bad)}")
    if good:
        g = np.array(good) * 1000
        print(f"  clip timing vs TV (positive = narration late): median {np.median(g):+.0f} ms, "
              f"middle 90% {np.percentile(g, 5):+.0f} to {np.percentile(g, 95):+.0f} ms "
              "(excludes any error in the phone's own output-delay estimate)")
    for t, e, p in bad[:5]:
        print(f"   at {t:6.1f} s: clip {e['episode']} {e['position']:.1f}, truth {p['kind'] if p else 'none'}")
