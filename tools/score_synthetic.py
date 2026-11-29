"""Score extraction on the synthetic episode: clip timing and audio quality."""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, OUT  # noqa: E402
import json
import numpy as np
from scipy.io import wavfile

truth = json.load(open(f"{WORK}/syn/truth.json"))
det = json.load(open(f"{OUT}/SYN/clips.json"))["clips"]
for t in truth:
    hit = [d for d in det if d["ad_start"] < t["ad_end"] and d["ad_end"] > t["ad_start"]]
    s = " ".join(f"start {h['ad_start']-t['ad_start']:+.2f}s end {h['ad_end']-t['ad_end']:+.2f}s" for h in hit)
    print(f"true {t['ad_start']:6.2f}-{t['ad_end']:6.2f}: {len(hit)} detected  {s}")
false = [d for d in det if not any(d["ad_start"] < t["ad_end"] and d["ad_end"] > t["ad_start"] for t in truth)]
print("false clips:", len(false))

sr, y = wavfile.read(f"{OUT}/SYN/narration_ad_timeline.wav")
_, r = wavfile.read(f"{WORK}/syn/SYN_truth.wav")
n = min(len(y), len(r)); y, r = y[:n].astype(float), r[:n].astype(float)
def sisdr(est, ref):
    a = est @ ref / (ref @ ref); e = est - a * ref
    return 10 * np.log10((a * a * (ref @ ref)) / (e @ e))
ins = np.zeros(n, bool)
for t in truth: ins[int(t["ad_start"]*sr):int(t["ad_end"]*sr)] = True
print(f"SI-SDR inside narration: {sisdr(y[ins], r[ins]):.1f} dB (higher is better; >15 dB is clean)")
leak = 10*np.log10((y[~ins]**2).sum() / ((y[ins]**2).sum()))
print(f"energy outside true narration vs inside: {leak:.1f} dB")
