# How AD Sync works

This describes the approach rather than the iPhone code, so that the Android app can follow it. The iPhone implementation is in `apps/ios/Shared/`. Numbers are from testing with South Park season 28 on an iPhone 17 Pro.

## Inputs

- **AD mix:** the programme's soundtrack with the describer mixed in, one audio file per episode (from AudioVault, usually MP3).
- **Subtitles (optional, recommended):** one SRT file per episode in the programme's language (from OpenSubtitles).
- **The TV:** heard live through the phone's microphone.

We do not need the video or a clean soundtrack.

## Step 1: preparation (once per season, on the phone)

1. **Transcribe** each AD mix with word timings. On iPhone this uses Apple's on-device SpeechAnalyzer.
2. **Match against the subtitles.** Words that line up with a subtitle are dialogue. Speech that matches no subtitle is likely narration.
3. **Decide the unclear phrases** with an on-device language model, which is told what narration usually sounds like: short, present tense, describing what's on screen.
4. **Narrator voice model.** A sound classifier is trained on the phrases already labelled (narrator against everything else). It then scores the whole track, which catches narration the text steps missed and rejects characters' lines.
5. **Clean narration clips.** The describer's voice is isolated from the mix, using Apple's voice isolation on iPhone, so the phone plays only the voice and not a second copy of the programme.
6. **Fingerprints.** Audio fingerprints of each AD mix are built so the microphone can be matched against it later.

Result: South Park S28 (5 episodes) takes about 4 minutes on the phone, and matches the Mac pipeline at 98 to 100% of narration time.

## Step 2: watching (sync)

1. **Find the place.** The microphone audio is fingerprinted continuously and looked up against the chosen episode (or the whole season, if the viewer isn't sure which). Each lookup uses 4 seconds of audio, or 8 if 4 finds nothing. A lock needs two recent lookups that agree on the episode and on where it started, to within 0.1 seconds.
2. **Go with the show.** TV playback runs at a fixed rate, so after a lock the app plays narration on a steady clock. For about 15 seconds it double-checks the lock. After that it runs freely and only makes small corrections on strong matches. It never drops the lock just because a scene is quiet or the describer is talking over it.
3. **The viewer is in control.** Pause remembers the position. Resume looks for the programme near where it was. Re-sync searches from scratch (for example after an ad break or skipping ahead).
4. **Playback.** Narration clips play on time to within about 10 ms. Playback can join in the middle of a line, keeps going with the screen locked, and pauses if the headphones disconnect.

## Design principles

- Identify the programme, then stay with it until the viewer interrupts. Don't try to automate everything.
- Do the heavy preparation automatically and keep the watching screen simple.
- VoiceOver first: every control is labelled, status changes are announced, and Magic Tap pauses and resumes.
- Everything stays on the device. The viewer signs in to AudioVault and OpenSubtitles with their own accounts.
