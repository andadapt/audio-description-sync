"""Folder layout, per show. Pick the show with the SHOW environment variable:

    SHOW=bobs-burgers-s15 .venv/bin/python -I tools/<script>.py E01

media/<show>/ad/E01.mp3      AD mix (programme with narration), as supplied
media/<show>/video/E01.*     video release (its audio is the clean programme)
media/<show>/subs/E01.srt    subtitles
media/<show>/sources.tsv     original file names and where each file came from
work/<show>/...              regenerable intermediate files (wav16, wav44, timemap, apple, ...)
output/<show>/...            results and listening files
apps/ios/results/<show>/   results copied back from the phone
work/bin, work/models        shared binaries and models
"""
import os

SHOW = os.environ.get("SHOW", "south-park-s28")
MEDIA = f"media/{SHOW}"
WORK = f"work/{SHOW}"
OUT = f"output/{SHOW}"
# RESULTS_DIR overrides where results are read from (for example output/<show>/mac for Mac runs).
RESULTS = os.environ.get("RESULTS_DIR", f"apps/ios/results/{SHOW}")
BIN = "work/bin"
