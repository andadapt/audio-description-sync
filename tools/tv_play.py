"""Play a session (tools/tv_session.py) through the Mac speakers, like a TV, and record when
playback started, so a phone's sync log can be scored against it (tools/sync_report.py).

Made for a VoiceOver user whose Mac audio normally goes to headphones: it says (through the current
output) to disconnect the headphones, waits until the default output is the Mac's built-in speakers,
gives a spoken countdown through them, then plays. The session itself starts with three sync beeps,
which the phone detects to line up the clocks exactly.

usage: SHOW=<show> python tools/tv_play.py NAME [--volume 0.0-1.0] [--no-wait]
writes output/<show>/sessions/NAME/play.json: {"play_start": <unix time>, ...}
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import OUT  # noqa: E402
import argparse, json, re, subprocess, time

def default_output():
    """(name, transport, source) of the default output device, from system_profiler."""
    txt = subprocess.run(["system_profiler", "SPAudioDataType"], capture_output=True, text=True).stdout
    blocks = re.split(r"\n(?=\s{8}\S[^\n]*:\n)", txt)
    for b in blocks:
        if "Default Output Device: Yes" in b:
            name = b.strip().split("\n")[0].rstrip(":").strip()
            transport = (re.search(r"Transport: (.+)", b) or [None, ""])[1].strip()
            source = (re.search(r"Output Source: (.+)", b) or [None, ""])[1].strip()
            return name, transport, source
    return "", "", ""

def on_speakers():
    name, transport, source = default_output()
    return transport == "Built-in" and "headphone" not in (name + source).lower()

def say(text):
    subprocess.run(["say", text])

ap = argparse.ArgumentParser(); ap.add_argument("name"); ap.add_argument("--volume", type=float, default=1.0)
ap.add_argument("--no-wait", action="store_true", help="don't wait for the built-in speakers")
a = ap.parse_args()
d = f"{OUT}/sessions/{a.name}"
if not a.no_wait and not on_speakers():
    say("Disconnect your headphones when you're ready. I'll start when the Mac speakers are on.")
    print(f"Waiting for the built-in speakers (now: {default_output()[0]})...")
    while not on_speakers():
        time.sleep(1)
    time.sleep(1)
say("Speakers on. Starting in 5, 4, 3, 2, 1.")
t0 = time.time()
p = subprocess.Popen(["afplay", "-v", str(a.volume), f"{d}/session44.wav"])
json.dump({"play_start": t0, "note": "time.time() just before afplay started; the sync beeps give the exact alignment"},
          open(f"{d}/play.json", "w"), indent=1)
print(f"Playing {d}/session44.wav (started at {t0:.3f}).")
p.wait()
say("Session finished. You can stop listening on the phone.")
print(f"Finished after {time.time() - t0:.0f} s. play_start = {t0:.3f}")
