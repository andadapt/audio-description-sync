# Narrator voice: credit lines, voice isolation and a better sound model

Date: 2026-12-06. Mac only. The app code (`apps/ios/Shared`) was not changed; the tests rerun the voice step on saved transcripts with `tools/voicexp`.

## Short answer

- **With subtitles:** two changes, both generic, move Bob's Burgers from 97.2% to 99.2% precision (word by word) and recall from 95.5% to 96.1 to 96.6%. South Park was already near the ceiling and gains a little.
  1. Train and score the voice model on **voice-isolated audio** (Apple's sound isolation removes music and effects first).
  2. Use Create ML's **VGGish** sound features instead of the default.
- **Without subtitles:** start the voice model from the **credit lines the describer reads**, then let it clean itself over 3 rounds. Precision goes from about 64% (Bob's) and 88% (South Park) at best to **98.2% and 99.7%**, with recall 93% and 97%.
- Not every show reads end credits. South Park reads them at the end (about 13 s an episode). Bob's Burgers doesn't; its describer says "Bob's Burgers has been described by the Media Access Group at WGBH" in the first 15 s (about 4 s). So look for credit-style lines **at either end**, including "described by".

## How it was scored

- Both shows: South Park S28 E01 to E05, Bob's Burgers S15 E01 to E10, OpenSubtitles files from 2026-12-05.
- **New: word by word.** Each recognised word counts as narration if its midpoint lies in narration in both answer keys; words where the keys disagree are left out. The old phrase-based score counted some real narration as wrong: a transcript phrase often starts a second or two early, so the narration covers just under half of it ("He reaches for the shampoo bottle." runs 19.7 to 23.4 s, the narration 21.7 to 23.5 s).
- Precision: of the words played as narration, how many are narration. Recall: of the narration words, how many are played.

## With subtitles

Word by word, precision then recall:

- **Today's app:** South Park 99.79%, 98.37%. Bob's 97.19%, 95.51%.
- **Plus voice isolation:** South Park 99.87%, 98.53%. Bob's 98.85%, 95.09%.
- **Plus voice isolation and VGGish:** South Park 99.87%, 98.61%. Bob's 99.18%, 96.13%.
- **Plus a wider "add" rule** (a phrase with voice above 0.7 may be up to 60% in the subtitles, not 30%): South Park unchanged. Bob's 99.18%, 96.55%.

Other things tried that didn't help:
- Splitting phrases where the subtitle match switches (mixed narration and dialogue). Recall up about 1 point, but as many new wrong words as found ones.
- A small neural network instead of logistic regression: no better, 3 to 10 times slower to train.
- Other window lengths for the default features: worse.
- Self-cleaning rounds with subtitles: a few words either way.
- Retuning the veto and rescue thresholds: at most 6 words better.

Why it helps: the old voice model mostly answered "is there music or an effect here" as much as "whose voice is this". About 80% of phrases scored exactly 0 and many exactly 0.5 or 1. With isolation and VGGish, real narration the language model calls dialogue now scores 0.88 to 1.0 ("He gives money to Bob.", "Tina, cheeses Tammy.").

What's left on Bob's (23 wrong words, about 100 missed):
- About a third are single words at the edge of a dialogue phrase that's fully in the subtitles. That's answer-key timing, not something to fix.
- Narration heard unclearly by the recogniser (confidence under 0.8), which the rules don't trust.
- Narration and dialogue run together in one phrase.

## Without subtitles

The voice model needs examples of the narrator. Today's fallback takes the language model's narration picks, which are mostly character lines, so it learns a mix of voices.

New method:
1. **Round 0:** narrator examples are only the credit-style lines (`isCreditLine` plus "described by", "audio description", "narrated by"). South Park: 12 clips. Bob's: 11 clips. "Other" examples are phrases the language model calls dialogue.
2. **Rounds 1 to 3:** add phrases the language model calls narration, heard clearly, that the previous round scored at least 0.7. Drop narrator examples that fell below 0.5 (credit lines are always kept).
3. **Decision:** the language model says narration and the voice score is above 0.5.

Word by word, precision then recall (voice isolation and VGGish in every run):

- **Today's fallback rule:** South Park 52.6%, 99.0%. Bob's 24.0%, 97.0%.
- **Today's training, best decision rule:** South Park 87.5%, 94.5%. Bob's 63.7%, 78.6%.
- **Credit lines only, no rounds:** South Park 93.7%, 96.3%. Bob's 91.5%, 85.4%.
- **Credit lines, 3 rounds, bar 0.7:** South Park **99.65%, 96.95%**. Bob's **98.18%, 93.20%**.

Notes:
- With a bar of 0.5, South Park got better with each round but Bob's got worse after round 1, as character voices crept back in. The 0.7 bar is stable from 1 to 3 rounds on both shows.
- A bar of 0.9 gives 100% precision on South Park and 99.2% on Bob's, but loses 1 to 2 points of recall.
- If an AD track has no credit-style line at all, this method has no starting point. Then the app should say subtitles are needed.

## Cost

- Voice isolation of whole episodes on the Mac (M6): about 15 s per episode, done once. Not measured on the phone. The app already isolates the narration clips for playback, so one whole-episode pass could serve both.
- The voice step with VGGish takes about 37 s for 10 episodes on the Mac, a little faster than now.
- Without subtitles, the language model still reads every phrase: about 2 minutes an episode on the Mac.
- VGGish is in the iOS 27.2 SDK (`MLSoundClassifier.ModelParameters.FeatureExtractorType.vggish`, iOS 15 and later). This is checked against the SDK only; it hasn't run on the phone.

## Suggested app changes (not made)

1. Voice step: VGGish features, on voice-isolated audio.
2. "Add" rule: allow up to 60% subtitle match when the voice score is above 0.7.
3. Credit rule: add "described by", "audio description" and "narrated by" wording.
4. No-subtitle fallback: the credit-seeded training above, instead of failing with "Missing data for label other".

Each should be checked on the phone for time and memory before it ships.

## Reproducing

- Build: `swiftc -O apps/ios/Shared/*.swift tools/voicexp/main.swift -o work/voicexp/voicexp`
- With subtitles: `ISOLATE=1 FX=vgg ISO_CACHE=work/voicexp/iso voicexp voice media/<show> output/<show>/opensubs_dec05 <out> E01 …`
- Without subtitles: `voicexp labelall output/<show>/opensubs_dec05 <nosubs dir> E01 …`, then `ISOLATE=1 FX=vgg SEED=credits OTHER=lm ROUNDS=3 ADDV=0.7 voicexp voice media/<show> <nosubs dir> <out> E01 …`
- Score: `tools/voicexp/score_words.py <show> <out> output/<show>/opensubs_dec05 E01 …` (with subtitles) or `tools/voicexp/nosubs_score.py <show> output/<show>/opensubs_dec05 <out> -- E01 …`
