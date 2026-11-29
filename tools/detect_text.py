"""Find AD narration from the AD mix alone, using a transcript + subtitles.

Idea: everything said in the AD mix is either dialogue (which is in the
subtitles) or narration (which isn't). Align the Whisper transcript's words to
the subtitle words; runs of unmatched words are narration.

inputs:  work/asr/<ep>.json  (whisper-cli -ojf --dtw ... on the AD mix)
         work/subs/<ep>.srt  (subtitles; timing only needs to be roughly right)
outputs: output/<show>/<ep>/text_clips.json (AD-mix timeline) and a score vs
         output/<show>/<ep>/clips.json (reference-based ground truth), if present.

usage: python tools/detect_text.py E01 [E02 ...]
"""
import os as _os, sys as _sys
_sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from paths import WORK, OUT  # noqa: E402
import difflib
import json
import os
import re
import sys
import numpy as np

GAP_S = 1.0        # unmatched words closer than this join into one clip
MIN_WORDS = 3      # shorter unmatched runs are treated as ASR noise
MIN_BLOCK = 2      # matching runs shorter than this don't count as dialogue
PAD_S = 0.15
LOCAL_TOL_S = 4.0  # subtitle cues may start up to this far from the spoken word


NUM = "zero one two three four five six seven eight nine ten eleven twelve".split()
EXPAND = {"wanna": ["want", "to"], "gonna": ["going", "to"], "gotta": ["got", "to"],
          "kinda": ["kind", "of"], "outta": ["out", "of"], "lemme": ["let", "me"],
          "gimme": ["give", "me"], "ok": ["okay"], "mr": ["mister"], "mrs": ["missus"]}


def norm_tokens(w):
    """Normalise one written word into comparable tokens (handles 6-7, wanna, Mr.)."""
    out = []
    for part in re.split(r"[-\u2014\u2013/]", w.lower()):
        n = re.sub(r"[^a-z0-9]", "", part)
        if not n:
            continue
        if n.isdigit() and int(n) < len(NUM):
            out.append(NUM[int(n)])
        else:
            out.extend(EXPAND.get(n, [n]))
    return out


def asr_words(path):
    """Words with start/end seconds from whisper.cpp full JSON with DTW timings."""
    words = []
    for seg in json.load(open(path))["transcription"]:
        for tok in seg["tokens"]:
            text = tok["text"]
            if text.startswith("[_") or tok["t_dtw"] < 0:
                continue
            t = tok["t_dtw"] / 100
            if text.startswith(" ") or not words:
                words.append({"w": text.strip(), "start": t, "end": t + 0.3, "p": tok["p"]})
            else:
                words[-1]["w"] += text
    for a, b in zip(words, words[1:]):
        a["end"] = min(a["end"], max(b["start"], a["start"] + 0.05))
    out = []
    for w in words:
        for n in norm_tokens(w["w"]):
            out.append({**w, "n": n})
    return out


def ts(s):
    h, m, rest = s.split(":")
    sec, ms = rest.split(",")
    return int(h) * 3600 + int(m) * 60 + int(sec) + int(ms) / 1000


def sub_words(path):
    txt = open(path, encoding="utf-8", errors="ignore").read().replace("\r", "")
    out = []
    for a, b, t in re.findall(r"(\d+:\d+:\d+,\d+) --> (\d+:\d+:\d+,\d+)\n(.*?)(?:\n\n|\Z)", txt, re.S):
        t = re.sub(r"<[^>]+>|\{[^}]*\}|\[.*?\]|\(.*?\)|♪", " ", t)
        for w in t.split():
            for n in norm_tokens(w):
                out.append({"n": n, "start": ts(a), "end": ts(b)})
    return out


def detect(ep):
    aw, sw = asr_words(f"{WORK}/asr/{ep}.json"), sub_words(f"{WORK}/subs_mkv/{ep}.srt")
    sm = difflib.SequenceMatcher(None, [w["n"] for w in aw], [w["n"] for w in sw], autojunk=False)
    blocks = [b for b in sm.get_matching_blocks() if b.size >= MIN_BLOCK]
    # Rough global offset between transcript and subtitle clocks, to reject
    # matches that are far out of place in time.
    # Subtitle cue times vs transcript times should agree with the *local*
    # offset (which changes by up to a few seconds across act breaks).
    diffs = np.array([aw[b.a]["start"] - sw[b.b]["start"] for b in blocks])
    sizes = np.array([b.size for b in blocks])
    med = float(np.median(diffs))
    matched = np.zeros(len(aw), bool)
    for i, b in enumerate(blocks):
        nb = slice(max(0, i - 6), i + 7)
        big = sizes[nb] >= 4
        local = np.median(diffs[nb][big]) if big.any() else med
        tol = LOCAL_TOL_S + (0 if b.size >= 4 else -1.5)
        if abs(diffs[i] - local) < tol:
            matched[b.a:b.a + b.size] = True

    clips, run = [], []
    for w, m in zip(aw, matched):
        if m:
            if run:
                clips.append(run)
            run = []
            continue
        if run and w["start"] - run[-1]["end"] > GAP_S:
            clips.append(run)
            run = []
        run.append(w)
    if run:
        clips.append(run)
    def words_in(r):  # collapse tokens that came from the same written word
        seen, ws = set(), []
        for w in r:
            k = (w["start"], w["w"])
            if k not in seen:
                seen.add(k); ws.append(w["w"])
        return ws
    clips = [{"ad_start": round(max(0, r[0]["start"] - PAD_S), 3), "ad_end": round(r[-1]["end"] + PAD_S, 3),
              "text": " ".join(words_in(r))} for r in clips if len(words_in(r)) >= MIN_WORDS]
    os.makedirs(f"{OUT}/{ep}", exist_ok=True)
    json.dump({"episode": ep, "timeline": "AD mix (seconds)", "subtitle_offset_s": med, "clips": clips},
              open(f"{OUT}/{ep}/text_clips.json", "w"), indent=2)
    return clips, matched.mean()


def score(ep, det):
    path = f"{OUT}/{ep}/clips.json"
    if not os.path.exists(path):
        return None
    gt = json.load(open(path))["clips"]
    R = 100
    n = int(max([c["ad_end"] for c in gt + det]) * R) + R
    g, d = np.zeros(n, bool), np.zeros(n, bool)
    for c in gt:
        g[int(c["ad_start"] * R):int(c["ad_end"] * R)] = True
    for c in det:
        d[int(c["ad_start"] * R):int(c["ad_end"] * R)] = True
    prec, rec = (g & d).sum() / max(1, d.sum()), (g & d).sum() / max(1, g.sum())
    found = sum(d[int(c["ad_start"] * R):int(c["ad_end"] * R)].mean() > 0.5 for c in gt)
    real = sum(g[int(c["ad_start"] * R):int(c["ad_end"] * R)].mean() > 0.3 for c in det)
    return {"time_precision": prec, "time_recall": rec, "gt_clips_found": f"{found}/{len(gt)}",
            "detected_clips_real": f"{real}/{len(det)}"}


if __name__ == "__main__":
    for ep in sys.argv[1:]:
        det, frac = detect(ep)
        s = score(ep, det)
        line = f"{ep}: {len(det)} clips, {100*frac:.0f}% of transcript words matched subtitles"
        if s:
            line += (f" | time precision {100*s['time_precision']:.0f}% recall {100*s['time_recall']:.0f}%"
                     f" | reference clips found {s['gt_clips_found']}, detected clips real {s['detected_clips_real']}")
        print(line)
