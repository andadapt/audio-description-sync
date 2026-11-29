"""Identify episode + position from simulated phone-mic snippets of the TV audio.

usage: python tools/fingerprint_test.py
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK  # noqa: E402
import json, os, sys, time
import numpy as np
sys.path.insert(0, os.path.dirname(__file__))
from align import load
from fingerprint import Catalog, SR
from sync_sim import room, ad_from_orig

rng = np.random.default_rng(3)
# Every episode of the show that has a time map (needs the video), or EPS="E01 E02" to choose.
EPS = os.environ.get("EPS", "").split() or sorted(f[:-5] for f in os.listdir(f"{WORK}/timemap") if f.endswith(".json") and f[1:3].isdigit())  # not SYN (synthetic copy of E03)
orig = {e: load(f"{WORK}/wav16/{e}_orig.wav")[1] for e in EPS}
tms = {e: json.load(open(f"{WORK}/timemap/{e}.json")) for e in EPS}
# Background chatter: several time-reversed stretches mixed, so it sounds like
# talk and music but cannot match anything in the catalog.
_b = load(f"{WORK}/wav16/E03_ad.wav")[1][::-1]
babble = sum(np.roll(_b, k * 977_000) for k in range(3))


def mic(e, t0, L, snr_db):
    n = int(L * SR)
    q = room(orig[e][int(t0 * SR):int(t0 * SR) + n], snr_db)
    b = babble[rng.integers(0, len(babble) - n):][:n]
    noise = b / (np.std(b) + 1e-9) + 0.3 * rng.standard_normal(n)
    return q + noise / np.std(noise) * 10 ** (-snr_db / 20)


def run(cat, eps, L, snr_db, trials=40):
    rows = []
    for _ in range(trials):
        e = eps[rng.integers(len(eps))]
        t0 = rng.uniform(30, len(orig[e]) / SR - 30)
        s = time.time()
        r = cat.query(mic(e, t0, L, snr_db))
        dt = time.time() - s
        truth = ad_from_orig(tms[e], t0)
        rows.append((r, e, truth, dt))
    return rows


t = time.time()
full = Catalog()
for e in EPS:
    full.add(e, load(f"{WORK}/wav16/{e}_ad.wav")[1])
full.build()
print(f"Catalog: 5 episodes ({sum(len(a) for a in full.audio)/SR/60:.0f} min), "
      f"{len(full.H):,} fingerprints, built in {time.time()-t:.0f}s, "
      f"{len(full.H)*14/1e6:.0f} MB as stored")

for snr in (15, 5):
    for L in (2, 3, 5):
        rows = run(full, EPS, L, snr)
        right_ep = [r for r, e, tr, _ in rows if r and r["episode"] == e]
        exact = [r for r, e, tr, _ in rows if r and r["episode"] == e and abs(r["time"] - tr) < 0.05]
        votes = [r["votes"] for r in right_ep]
        print(f"{L}s @ noise {snr} dB below TV: right episode {len(right_ep)}/{len(rows)}, "
              f"right episode AND position within 50 ms {len(exact)}/{len(rows)}, "
              f"median votes {np.median(votes) if votes else 0:.0f}, "
              f"median lookup {1000*np.median([d for *_, d in rows]):.0f} ms")

# Not in catalog: index 4 episodes, query the 5th. Votes should stay low.
part = Catalog()
for e in EPS:
    if e != "E03":
        part.add(e, load(f"{WORK}/wav16/{e}_ad.wav")[1])
part.build()
for L in (3, 5):
    rows = run(part, ["E03"], L, 15)
    v = [r["votes"] if r else 0 for r, *_ in rows]
    print(f"NOT in catalog, {L}s: best votes median {np.median(v):.0f}, max {max(v)}")
