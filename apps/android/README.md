# AD Sync for Android

There is no Android app yet. This folder holds only the engine: the part that works out where the TV is in a programme and stays in time with it. It has no screens, doesn't use the microphone and plays nothing.

## What exists

`engine/` is plain Java using only the standard library, so a Kotlin app can use it as it is. It's a port of the iPhone's engine in `apps/ios/Shared/`.

- **Fingerprints** (`Fingerprint`, `EpisodeFingerprints`): made from a described soundtrack and saved. The files are the same format as the iPhone's, and each app's engine can open the other's.
- **Finding the place and staying in sync** (`FingerprintCatalog`, `SyncEngine`): includes pause, resume, re-sync, gaps in the sound and advert breaks.
- **Speed matching** (`SpeedVariant`, `SpeedWarp`): for films that run about 4% faster on European TV.
- **Subtitles** (`Subtitles`): reads SRT text and works out which spoken phrases the subtitles explain. The rest may be the describer.

The engine takes sound as mono, 16,000 samples a second, with values from -1 to 1. Run it away from the thread that handles the screen. For playback, ask `positionAt` where the programme is now.

It has only been run on a Mac, with made-up sound. It hasn't been tried on Android, or with a real TV or programme.

## Testing it

Run `apps/android/engine/test.sh`. It needs JDK 17 or later, and takes a minute or two. It works in a temporary folder, which it deletes, and downloads nothing.

On a Mac with Xcode's `swiftc`, it also compiles the iPhone's own engine files, gives both engines the same made-up sound, and checks that they agree. These differences are allowed:

- Fingerprints: 99.5% must be the same. Tiny rounding differences change a few.
- Places found, and every entry in the sync log: within 1 millisecond.
- Speed-converted sound: within 0.0001, where full volume is 1.
- Subtitle words and matches: none.

With the iPhone engine as it is on `main`, 6 of the 28 comparisons fail. This engine makes fingerprints from the 16-bit samples it saves, and the iPhone's `makePart` makes them from the decoded sound before that rounding. In made-up sound with silence and empty frequencies, that changes many of them. When `makePart` rounds first too, all 28 pass.

To leave the Swift comparison out, use `test.sh --java`.

If you change a number in the iPhone's engine, change it here too. The comparison will usually fail until you do.

## What remains

- An Android project to hold the engine and the app.
- Decoding soundtracks (MP3 and others) and converting them to 16,000 samples a second.
- Listening through the microphone, including with the screen locked.
- Playing narration in time, and the full soundtrack option.
- Transcription with word timings.
- Finding the narration: the language model, narrator voice model and voice isolation all use Apple's tools on the iPhone, so each needs an Android replacement. Until then, the full soundtrack option needs only the fingerprints.
- Reading the narration files that the iPhone's pipeline or a Mac makes.
- AudioVault and OpenSubtitles.
- Screens, built and tested with TalkBack first.

## Tools needed for the app

Android Studio, or the Android SDK command-line tools with Gradle, plus Kotlin. The SDK's licences have to be accepted by a person. Testing the microphone, timing and TalkBack needs a real Android phone. The engine should work on Android 7 (API level 24) or later, but that hasn't been checked.
