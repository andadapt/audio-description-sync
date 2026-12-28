# AD Sync

AD Sync is a phone app that plays audio description (AD) in time with a TV programme or film.

It listens to the TV through the phone's microphone and works out where you are in the programme. Then it plays only the describer's narration, usually through headphones in transparency mode, so you hear the TV as normal plus the description.

The iPhone app is a working prototype. An Android version is planned.

## How it works, in short

1. **Get the described audio.** In the app, you search for a show or film in [AudioVault](https://audiovault.net) and download a season. AudioVault is a library of described audio for blind and partially sighted people, and you need your own account.
2. **Find the narration.** The app works out which parts of the AD track are the describer and which are the programme. To do that, it transcribes the track, compares it with the subtitles, and uses an on-device language model and a narrator voice model. Subtitles come from [OpenSubtitles](https://www.opensubtitles.com). It then isolates the describer's voice.
3. **Sync with the TV.** When you start watching, the app matches what the microphone hears against audio fingerprints of the programme. Once it has found the place, it stays with the show. You stay in control: Pause, Resume and Re-sync are buttons, and Magic Tap pauses and resumes.

Everything runs on the phone. More detail, written to be shared by both the iPhone and Android apps, is in [docs/how-it-works.md](docs/how-it-works.md).

## Repository layout

- `apps/ios/`: the iPhone app (SwiftUI). The project is generated with [XcodeGen](https://github.com/yonaskolb/XcodeGen) from `project.yml`.
  - `App/`: the app's screens and services (Library, Watch, Settings, AudioVault, OpenSubtitles).
  - `Shared/`: the analysis and sync engine, shared with the Mac command-line tool.
  - `MacCLI/`: a Mac command-line tool (`adlab`) that runs the same engine for testing.
- `apps/android/`: the sync engine for the planned Android app. There is no app yet.
- `apps/labeller/`: a small web page for hand-checking narration clips.
- `tools/`: Python and Swift scripts used on a Mac to build answer keys, score results and simulate syncing.
- `docs/`: design notes shared across platforms.

## Building the iPhone app

You need a Mac with Xcode (the app targets iOS 27), XcodeGen and xcbeautify (`brew install xcodegen xcbeautify`).

1. Create `apps/ios/local.mk`. Git ignores it, so your details stay private.
   ```
   TEAM = <your Apple development team ID>
   DEVICE = <your iPhone's UDID>
   ```
   To find the UDID, run `xcrun devicectl list devices`.
2. Optional, for automatic subtitles: create an API consumer in your opensubtitles.com profile (under "API consumers"). Put its key in `apps/ios/LocalResources/opensubtitles_key.txt`, which git also ignores. Without a key the app still works, but you add subtitle files yourself and it's slower and less accurate.
3. Build and install: `make -C apps/ios install`. To launch it from the Mac: `make -C apps/ios run`.

## Mac tools

- Python 3 with numpy and scipy: `python3 -m venv .venv && .venv/bin/pip install -r tools/requirements.txt`.
- Also used: `ffmpeg` and `whisper-cpp` (Homebrew).
- Mac command-line engine: `swiftc -O apps/ios/Shared/*.swift apps/ios/MacCLI/main.swift -o work/bin/adlab`.
- Media, intermediate files and outputs go in `media/`, `work/` and `output/`. They aren't in the repository.

## Accessibility

The app is designed and tested with VoiceOver first.

## Credits

Subtitles provided by [OpenSubtitles.com](https://www.opensubtitles.com). Described audio from [AudioVault](https://audiovault.net), using the viewer's own account.

## Licence

MIT. See [LICENSE](LICENSE).
