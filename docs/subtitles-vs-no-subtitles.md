# Narration found with and without subtitles

Date: 2026-11-30. Mac run of the shared pipeline code (`apps/ios/Shared`), the same code the phone uses.

## Short answer

- **With subtitles, the app finds about the right amount of narration, and nearly all of it is real.**
- **Without subtitles, it finds the same real narration, but adds 2 to 3 times as many character lines on top.** Played back, those would repeat dialogue over the TV.
- Without subtitles, preparation also takes 3 to 5 times longer, because the language model has to read every line instead of about 1 in 5 (South Park) or 1 in 10 (Bob's Burgers).
- The app can't currently prepare a show with no subtitles at all. See "Bug found" below.

## What was tested

- South Park season 28, episodes 1 to 5 (2,512 transcript phrases).
- Bob's Burgers season 15, episodes 1 to 10 (6,653 transcript phrases).
- Each show was run twice, on the same transcripts:
  - **With subtitles:** the downloaded OpenSubtitles files.
  - **Without subtitles:** empty subtitle files, which is what the app does when an episode has none. Every phrase then goes to the language model.
- After that, both runs go through the narrator voice step.
- Scoring uses only phrases where the two independent answer keys agree (the project's usual "agreed phrases" measure):
  - South Park: 465 agreed narration phrases.
  - Bob's Burgers: 418 agreed narration phrases.
- Precision: of the lines found, how many are really narration. Recall: of the real narration, how much was found.

## South Park, 5 episodes

**With subtitles:**
- 458 narration phrases found, about 17 minutes of speech.
- Precision 99.3%, recall 96.8%.
- 3 wrong lines (on agreed phrases).
- Language model asked about 572 phrases. Total time 174 s.

**Without subtitles:**
- 845 narration phrases found, about 34 minutes of speech.
- Precision 55.9%, recall 97.4%.
- 357 wrong lines (on agreed phrases).
- Language model asked about all 2,512 phrases. Total time 503 s.

**How the two runs overlap:**
- 456 phrases found by both.
- 2 found only with subtitles.
- 389 found only without subtitles. 378 of those are lines that appear in the subtitles, so they are character dialogue.

**Narration found per episode, with subtitles then without:**
- E01: 92, then 162
- E02: 89, then 186
- E03: 74, then 130
- E04: 91, then 178
- E05: 112, then 189

## Bob's Burgers, 10 episodes

**With subtitles:**
- 465 narration phrases found, about 15 minutes of speech.
- Precision 95.9%, recall 94.3%.
- 17 wrong lines (on agreed phrases).
- Language model asked about 663 phrases. Total time 272 s.

**Without subtitles:**
- 1,490 narration phrases found, about 55 minutes of speech. That's about a quarter of the running time, above the 7 to 21% narration measured for this show.
- Precision 29.0%, recall 96.7%.
- 990 wrong lines (on agreed phrases).
- Language model asked about all 6,653 phrases. Total time 1,278 s.

**How the two runs overlap:**
- 451 phrases found by both.
- 14 found only with subtitles, mostly short describer lines such as "With Bob." and "With Ollie.".
- 1,039 found only without subtitles. 1,020 of those are in the subtitles, so they are dialogue.

**Narration found per episode, with subtitles then without:**
- E01: 32, then 158
- E02: 50, then 143
- E03: 55, then 167
- E04: 33, then 178
- E05: 46, then 167
- E06: 35, then 128
- E07: 42, then 125
- E08: 89, then 156
- E09: 45, then 131
- E10: 38, then 137

## Why the gap is so large

- From the words alone, the language model can't tell many character lines from narration. Plain statements read like description: news-report segments, a teacher announcing an assembly, a character explaining something in the third person. The subtitles settle this at once: if a line is in the subtitles, a character said it.
- The gap is worse for Bob's Burgers because it has much more dialogue and less narration (narration is 7 to 21% of running time, against 20 to 30% for South Park). More dialogue means more chances for a false alarm.
- The voice step barely helps without subtitles. Its "narrator" training examples are the language model's own picks, so they're already full of character voices, and the model learns that mixture. It removed 112 of 957 South Park lines and 443 of 1,933 Bob's lines, but most of what remained was still dialogue.
- Recall is about the same either way (97%, 97 to 98%). Subtitles don't help find narration. They help reject dialogue.

## Time

Mac times, whole season run:
- South Park: 174 s with subtitles, 503 s without (2.9 times longer).
- Bob's Burgers: 272 s with subtitles, 1,278 s without (4.7 times longer).
- Nearly all the extra time is the language model, at about 0.16 s per phrase on the Mac. The phone measured about 0.34 s per phrase earlier, so a 10-episode Bob's season without subtitles would take roughly 40 minutes of model time on the phone, against about 4 with subtitles.

## Bug found: no subtitles means preparation fails

- The voice step learns "other voices" only from phrases that are at least 80% in the subtitles (`trainingLabel` in `apps/ios/Shared/VoiceModel.swift`).
- With no subtitles there are no such phrases, so training stops with "Missing data for label other". In the app, the whole title would end with "Processing failed".
- For this test only, a scratch copy also used phrases the language model called dialogue (1 second or longer) as "other" examples. That doesn't change the with-subtitles results, because phrases with subtitles are never sent to the language model. **The app code hasn't been changed.**

## What this suggests

- Keep subtitles as the main path. The 2026-11-28 decision stands, and these numbers back it up strongly on both shows.
- Without subtitles, the current code would play roughly 1 wrong line for every right one on South Park, and about 2 wrong for every right one on Bob's Burgers. That isn't usable as it stands.
- If a no-subtitle fallback is wanted later:
  1. Fix the crash, using the dialogue fallback above or a clear "subtitles needed" message.
  2. Try the self-cleaning voice training from the 2026-11-28 test (`tools/nosubs.py`: 3 rounds, keeping only narrator clips the previous round agrees with, plus recogniser confidence). On South Park E01 to E03 it reached about 95% precision and 74% recall against the older energy key, far better than the 56% here. It isn't in the shared code yet, and hasn't been tried on Bob's Burgers.

## Reproducing

- Build: `swiftc -O apps/ios/Shared/*.swift apps/ios/MacCLI/main.swift -o adlab`
- With subtitles: `adlab season media/<show> <out>/subs`
- Without subtitles: make a media folder with `ad/` linked to the real one and empty `subs/E0x.srt` files, then run `adlab season` on it. This needs the dialogue fallback above, or it stops at the voice step.
- Scored per phrase against `output/<show>/<ep>/clips.json` and `text_key.json`, agreed phrases only, matching `tools/compare_keys.py`.
