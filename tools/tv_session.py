"""Build a scripted "viewing session" from a show's clean video soundtrack (what a TV plays),
with ground truth, for testing sync (the Mac-as-TV rig).

The session: three sync beeps, then watching, jumps forward and back, a pause, an ad break (another
show's audio), an episode switch and a quieter stretch. Ground truth gives, for every part, the
episode and the AD-track position (video time mapped through work/<show>/timemap).

usage: SHOW=<show> python tools/tv_session.py NAME [--mic SNR_DB] [--ad-show OTHER_SHOW] [--dense] [--part EP:START:DUR[:GAIN] | pause:DUR | ad:START:DUR[:GAIN]]...
writes output/<show>/sessions/NAME/
  session16.wav   16 kHz mono, for `adlab synctest` (with --mic: band-limited, reverb, noise)
  session44.wav   44.1 kHz mono, clean, to play through the Mac speakers
  truth.json      parts with session times, episode and AD position at each part's start
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, OUT, SHOW  # noqa: E402
import argparse, json, os, sys
import numpy as np
from scipy.io import wavfile
from scipy.signal import butter, sosfilt, fftconvolve

ap = argparse.ArgumentParser()
ap.add_argument("name")
ap.add_argument("--mic", type=float, default=None, help="simulate a phone mic across a room, noise this many dB below the TV")
ap.add_argument("--ad-show", default=None, help="show whose audio plays in the ad break (default: the other test show)")
ap.add_argument("--dense", action="store_true", help="start each part where the episode has the most narration "
                "(from output/<show>/mac/<ep>_voice.json), for narration playback tests")
ap.add_argument("--part", action="append", default=[], metavar="EP:VIDEO_START:DUR[:GAIN_DB]",
                help="play just these parts (repeatable), e.g. --part E05:1289:120, instead of the standard plan")
args = ap.parse_args()

eps = sorted(f[:-5] for f in os.listdir(f"{WORK}/timemap") if f.endswith(".json") and f[1:3].isdigit())
A, B = eps[min(2, len(eps) - 1)], eps[-1]          # main episode and the one we switch to
other = args.ad_show or ("bobs-burgers-s15" if SHOW != "bobs-burgers-s15" else "south-park-s28")

# (kind, episode, video start s, duration s, gain dB)
PLAN = [
    ("watch", A, 300, 60, 0),       # tune in mid-episode
    ("watch", A, 700, 45, 0),       # skip forward
    ("pause", None, 0, 8, 0),
    ("watch", A, 745, 30, 0),       # resume
    ("watch", A, 200, 40, 0),       # skip back
    ("ad", None, 400, 30, 0),       # ad break: another show's audio
    ("watch", B, 500, 60, 0),       # switch episode
    ("watch", B, 560, 30, -12),     # quieter
]

def dense_starts(ep, lengths, gap=90.0):
    """Video start times of non-overlapping windows (one per length) with the most narration, at
    least `gap` s apart, skipping the first 60 s (titles, theme) and the last 120 s (credits)."""
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from timemap import orig_time
    ph = [(s["start"], s["end"]) for s in json.load(open(f"{OUT}/mac/{ep}_voice.json")) if s["narration"]]
    tm = json.load(open(f"{WORK}/timemap/{ep}.json"))
    total = tm["segments"][-1]["end"]
    chosen = []
    for L in lengths:
        best, best_t = -1.0, 60.0
        t = 60.0
        while t + L < total - 120:          # skip the end credits
            if all(abs(t - c) >= gap for c, _ in chosen):
                share = sum(max(0, min(t + L, b) - max(t, a)) for a, b in ph)
                if share > best: best, best_t = share, t
            t += 5.0
        chosen.append((best_t, best))
    return [(float(orig_time(tm, [t])[0]), n) for t, n in chosen]

if args.dense:
    (a1, n1), (a2, n2), (a3, n3) = dense_starts(A, [60, 75, 40])
    (b1, m1), = dense_starts(B, [90])
    PLAN = [
        ("watch", A, round(a1), 60, 0),          # tune in
        ("watch", A, round(a2), 45, 0),          # skip
        ("pause", None, 0, 8, 0),
        ("watch", A, round(a2) + 45, 30, 0),     # resume
        ("watch", A, round(a3), 40, 0),          # skip
        ("ad", None, 400, 30, 0),
        ("watch", B, round(b1), 60, 0),          # switch episode
        ("watch", B, round(b1) + 60, 30, -12),   # quieter
    ]
    print(f"dense plan: narration seconds in chosen windows {n1:.0f}, {n2:.0f}, {n3:.0f} ({A}); {m1:.0f} ({B})")

if args.part:
    PLAN = []
    for spec in args.part:
        f = spec.split(":")
        if f[0] == "pause":                     # --part pause:DUR (TV paused, silence)
            PLAN.append(("pause", None, 0, float(f[1]), 0))
        elif f[0] == "ad":                      # --part ad:START:DUR[:GAIN] (another show's audio, from START s)
            PLAN.append(("ad", None, float(f[1]), float(f[2]), float(f[3]) if len(f) > 3 else 0))
        else:
            PLAN.append(("watch", f[0], float(f[1]), float(f[2]), float(f[3]) if len(f) > 3 else 0))

def ad_time(ep, t_orig):
    """Video time -> AD-track time, inverting the piecewise-linear time map."""
    tm = json.load(open(f"{WORK}/timemap/{ep}.json"))
    for s in tm["segments"]:
        t = (t_orig - s["a"]) / (1 + s["b"])
        if s["start"] - 0.5 <= t <= s["end"] + 0.5:
            return t
    s = tm["segments"][-1]
    return (t_orig - s["a"]) / (1 + s["b"])

CHIRP_TIMES = [0.0, 1.0, 2.0]   # session seconds at which each sync beep starts

def sync_chirp(sr, dur=0.5, f0=500.0, f1=4000.0):
    t = np.arange(int(dur * sr)) / sr
    return (0.5 * np.sin(2 * np.pi * (f0 * t + (f1 - f0) / (2 * dur) * t * t)) * np.hanning(len(t))).astype(np.float32)

def load(path):
    sr, x = wavfile.read(path)
    return sr, x.astype(np.float32) / 32768

def render(sr, wavdir):
    cache = {}
    def src(show, ep):
        k = (show, ep)
        if k not in cache:
            cache[k] = load(f"work/{show}/{wavdir}/{ep}_orig.wav")[1]
        return cache[k]
    # Three sync beeps (0.5 s rising sweeps, 500 Hz to 4 kHz) starting at 0, 1 and 2 s, then 2 s of
    # silence. The phone detects them to line its clock up with this session (CHIRP_TIMES).
    chirp = sync_chirp(sr)
    out = []
    for k in range(3):
        out += [chirp, np.zeros(sr - len(chirp), np.float32)]
    out.append(np.zeros(2 * sr, np.float32))
    parts, truth, pos = [], [], 5.0
    for kind, ep, start, dur, gain in PLAN:
        n = int(dur * sr)
        if kind == "watch":
            x = src(SHOW, ep)[int(start * sr):int(start * sr) + n]
        elif kind == "ad":
            oeps = sorted(f[:-9] for f in os.listdir(f"work/{other}/{wavdir}") if f.endswith("_orig.wav"))
            x = src(other, oeps[0])[int(start * sr):int(start * sr) + n]
        else:
            x = np.zeros(n, np.float32)
        out.append(x * 10 ** (gain / 20))
        truth.append({"kind": kind, "episode": ep, "session_start": round(pos, 3), "session_end": round(pos + len(x) / sr, 3),
                      "video_start": start if ep else None, "ad_start": round(ad_time(ep, start), 3) if ep else None,
                      "gain_db": gain})
        pos += len(x) / sr
    return np.concatenate(out).astype(np.float32), truth

outdir = f"{OUT}/sessions/{args.name}"
os.makedirs(outdir, exist_ok=True)
x44, truth = render(44100, "wav44")
wavfile.write(f"{outdir}/session44.wav", 44100, (np.clip(x44, -1, 1) * 32767).astype(np.int16))
x16, _ = render(16000, "wav16")
if args.mic is not None:
    sr = 16000
    x16 = sosfilt(butter(4, [150, 6000], "bandpass", fs=sr, output="sos"), x16)
    ir = np.exp(-np.arange(int(0.4 * sr)) / (0.08 * sr)) * np.random.default_rng(1).standard_normal(int(0.4 * sr))
    ir[0] = 4.0
    x16 = fftconvolve(x16, ir / np.abs(ir).sum() * 4)[:len(x16)]
    babble = load(f"work/{other}/wav16/" + sorted(f for f in os.listdir(f"work/{other}/wav16") if f.endswith("_orig.wav"))[-1])[1]
    babble = babble[::-1][:len(x16)]
    babble = np.pad(babble, (0, max(0, len(x16) - len(babble))))
    rms = lambda v: np.sqrt(np.mean(v[np.abs(v) > 1e-4] ** 2)) if np.any(np.abs(v) > 1e-4) else 1e-4
    x16 = x16 + babble * rms(x16) / rms(babble) * 10 ** (-args.mic / 20) + 0.002 * np.random.default_rng(2).standard_normal(len(x16))
x16 = x16 / max(1e-6, np.max(np.abs(x16))) * 0.9
wavfile.write(f"{outdir}/session16.wav", 16000, (x16 * 32767).astype(np.int16))
json.dump({"show": SHOW, "episodes": [A, B], "ad_show": other, "mic_snr_db": args.mic, "chirp_times": CHIRP_TIMES, "parts": truth},
          open(f"{outdir}/truth.json", "w"), indent=1)
print(f"{outdir}: {len(x44) / 44100:.0f} s session, parts:")
for p in truth:
    print(f"  {p['session_start']:6.1f}-{p['session_end']:6.1f}  {p['kind']:5s} {p['episode'] or '':4s} "
          + (f"video {p['video_start']} s = AD {p['ad_start']:.2f} s" if p["episode"] else "") + (f"  {p['gain_db']} dB" if p["gain_db"] else ""))
