"""Build a listening file of the phrases the voice clue changed, each introduced by a
spoken label (macOS `say`). Clips are cut from the AD MP3 with 0.5 s padding.

usage: python tools/listen_changes.py OUT.m4a [dropped|added|all] E01 E02 E03
reads apps/ios/results/<show>/<ep>_voice.json; writes OUT.m4a and OUT.txt
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import MEDIA, RESULTS  # noqa: E402
import glob, json, os, subprocess, sys, tempfile

out, which, eps = sys.argv[1], sys.argv[2], sys.argv[3:]
tmp = tempfile.mkdtemp()
parts, notes = [], []

def run(*a):
    subprocess.run(a, check=True, capture_output=True)

for ep in eps:
    mp3 = f"{MEDIA}/ad/{ep}.mp3"
    for s in json.load(open(f"{RESULTS}/{ep}_voice.json")):
        if s["narration"] == s["narrationBefore"]:
            continue
        kind = "added" if s["narration"] else "dropped"
        if which != "all" and which != kind:
            continue
        n = len(notes)
        label = f"Clip {n + 1}. Episode {int(ep[1:])}, {int(s['start'])} seconds, {kind}."
        notes.append(f"{label} Voice score {s['voice']:.2f}. Transcript: {s['text']}")
        lab = os.path.join(tmp, f"{n:02d}_label.wav")
        run("say", "-o", lab, "--data-format=LEI16@44100", label)
        clip = os.path.join(tmp, f"{n:02d}_clip.wav")
        a = max(0, s["start"] - 0.5)
        run("ffmpeg", "-y", "-ss", f"{a:.2f}", "-t", f"{s['end'] + 0.5 - a:.2f}", "-i", mp3,
            "-ac", "1", "-ar", "44100", "-af", "apad=pad_dur=1", clip)
        parts += [lab, clip]

lst = os.path.join(tmp, "list.txt")
open(lst, "w").write("".join(f"file '{p}'\n" for p in parts))
run("ffmpeg", "-y", "-f", "concat", "-safe", "0", "-i", lst, "-ac", "1", "-ar", "44100",
    "-c:a", "aac", "-b:a", "128k", out)
open(os.path.splitext(out)[0] + ".txt", "w").write("\n".join(notes) + "\n")
print(f"{len(notes)} clips -> {out}")
print("\n".join(notes))
