"""Time-to-lock test: simulate someone turning on the TV mid-episode.

The app listens continuously. Every second it fingerprints the last few
seconds of mic audio. It declares a lock when two consecutive lookups agree
on the same episode and a position that moved forward by ~1 s.
Reports how long locking took and whether the lock was right.

usage: python tools/lock_test.py [snr_db]
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK  # noqa: E402
import sys, os
sys.path.insert(0, os.path.dirname(__file__))
src = open(os.path.join(os.path.dirname(__file__), "fingerprint_test.py")).read().split("\nt = time.time()")[0]
exec(src)

snr = float(sys.argv[1]) if len(sys.argv) > 1 else 10
WIN, MAXWAIT = 4.0, 20
VERIFY = float(sys.argv[2]) if len(sys.argv) > 2 else 1.5  # fine waveform-match confidence needed
cat = Catalog()
for e in EPS:
    cat.add(e, load(f"{WORK}/wav16/{e}_ad.wav")[1])
cat.build()
times, wrong, never = [], 0, 0
for trial in range(60):
    e = EPS[trial % len(EPS)]
    start = rng.uniform(30, len(orig[e]) / SR - 60)
    audio = mic(e, start, MAXWAIT + WIN, snr)  # one continuous mic recording
    prev, locked = None, None
    for k in range(2, MAXWAIT + 1):           # after k seconds of listening
        a = max(0, k - WIN)
        r = cat.query(audio[int(a * SR):int(k * SR)])
        if r and r["votes"] >= 5 and r["verify"] >= VERIFY:
            cur = (r["episode"], r["time"] - a)  # implied reference time at mic t=0
            if prev and prev[0] == cur[0] and abs(prev[1] - cur[1]) < 0.1:
                locked = (k, cur)
                break
            prev = cur
        else:
            prev = None
    if not locked:
        never += 1
        continue
    k, (ep, t_at0) = locked
    truth = ad_from_orig(tms[e], start)
    if ep != e or abs(t_at0 - truth) > 0.05:
        wrong += 1
        print(f"  wrong: true {e} {truth:.2f}s -> got {ep} {t_at0:.2f}s ({t_at0-truth:+.3f}s)")
    else:
        times.append(k)
times = np.array(times)
print(f"verify >= {VERIFY}, noise {snr:.0f} dB below TV, 60 tune-ins across {len(EPS)} episodes:")
print(f"  locked correctly {len(times)}, locked WRONG {wrong}, no lock within {MAXWAIT}s {never}")
if len(times):
    print(f"  time to lock: median {np.median(times):.0f}s, 90th percentile {np.percentile(times, 90):.0f}s, max {times.max()}s")
