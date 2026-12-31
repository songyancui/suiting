<p align="center">
  <a href="https://freemusicai.net/en.html"><img src="https://freemusicai.net/assets/brand/suiting.svg" width="64" alt="Suiting waveform"></a>
</p>

<h1 align="center">Suiting · 随听</h1>

<p align="center">
  <strong>Music that gets you.</strong><br>
  Generate music for free on your Mac and shape the next passage while you listen.
</p>

<p align="center">
  <a href="https://freemusicai.net/en.html#install"><strong>Mac preview and setup</strong></a> ·
  <a href="https://freemusicai.net/en.html#listen">Listen now</a> ·
  <a href="#build-from-source">Build from source</a> ·
  <a href="#local-models">Models</a> ·
  <a href="#security-and-permissions">Security</a> ·
  <a href="README.md">简体中文</a>
</p>

<p align="center">
  <img src="https://freemusicai.net/assets/images/player.png" width="35%" alt="Suiting playing First Glimpse">
  &nbsp;
  <img src="https://freemusicai.net/assets/images/models.png" width="59%" alt="Local model settings with Flash, Turbo and SFT">
</p>
<p align="center"><sub>Product website preview · Apple silicon · macOS 14+ · Chinese interface</sub></p>

Suiting is a SwiftUI music player that runs generative models on your Mac. While a song plays, press <kbd>⌘ L</kbd> and type `钢琴多一些，放慢一点` (more piano, a little slower). Buffered audio plays out while the new direction shapes what comes next.

| Listen first | What to listen for |
| --- | --- |
| [First Glimpse · 24 seconds](https://freemusicai.net/assets/audio/flash.m4a) | An opening track generated on a Mac with ACE Music V1 Flash. |

- **Learns your taste.** With listening memory on, favorites, replays and confirmed requests influence future music.
- **Free on your Mac.** Local generation and listening are free. Optional online services require separate authorization and may use account credits.
- **Uniquely yours.** Try two directions for a guitar passage. Let the piano take the lead, or ask for strings to join the accompaniment.

## 0.13.7 public preview

- **Change the voice.** Try “英文女声，96 BPM” (female vocals in English at 96 BPM), then “改成男声” (switch to male vocals). Recent replays and skips can change the suggested genre while preserving the requested voice and timing. A named genre still takes priority.
- **Keep listening.** Suitable tracks already on your Mac can play while the next one is prepared. LIVE can still pause if the queue runs out. You can correct a preference in your profile or choose “仅本次” for a session-only request.
- **Play saved favorites offline.** Once a local recording has been saved, you can replay the original from Favorites. Check pending saves before quitting if disk space is low.

## Build from source

> **[Mac preview and setup guide](https://freemusicai.net/en.html#install)**　Version 0.13.7 (build 22) has an ad hoc signature and no Apple notarization. Gatekeeper rejected it during testing. Full acceptance testing is incomplete. Review the risks and verify the source and SHA-256 before opening. GitHub’s Download ZIP contains source code. The Skill archive contains only assistant tools.

Use a Mac with Apple silicon and macOS 14 or later. You need Apple developer tools with Swift, the macOS SDK and `iconutil`. No model is required to build the player. Start in a clean directory because the script writes `随听.app` at the repository root.

```bash
git clone https://github.com/songyancui/suiting.git
cd suiting
bash native/build.sh
codesign --verify --deep --strict --verbose=2 ./随听.app
```

Once the build and signature check succeed, turn down the volume. Double-click `随听.app` in Finder or run `open ./随听.app` from the repository root. To keep it in your Applications folder, move it to `~/Applications`. Preserve any existing copy.

1. **Listen offline.** Sound may start immediately. Choose 先试听 (Preview) in 选择本地模型 (Choose a local model). You can listen without signing in, downloading weights or granting microphone access.
2. **Generate your first track.** ACE Music V1 Flash is preselected on a fresh start. Choose 下载并使用 (Download and use) to confirm. If you skipped setup or use another model, download Flash in 设置 → 本地 (Settings → Local) and select 使用 (Use) or 切换 (Switch) when ready. First setup needs an internet connection. Upgrades preserve your ACE selection.
3. **Wait for the new track.** Flash generates one song at a time. The opening music can play while the model starts. If the queue runs out, local LIVE waits for new music.

<details>
<summary>How does the source build differ from the website preview?</summary>

The public build uses a [synthesized opening](native/tools/Opening.swift), [programmatically drawn covers](native/Artwork.swift) and headphone placeholders. The original artwork, opening recording, site code, personal data and model weights are excluded. The website hosts the screenshots and samples above.

The [local packaging script](native/package.sh) creates a test ZIP and refuses to overwrite an existing archive. A separate build can have different archive and code hashes. Use checksums for the exact artifact you received.

</details>

## Local models

| Model | Approx. download | Best for |
| --- | ---: | --- |
| [ACE Music V1 Flash](native/ModelDownload.swift) | 10.87 GB | Preselected on first launch. Generates vocal and instrumental tracks. |
| [ACE-Step 1.5 Turbo](native/StepAssets.swift) | 7.71 GB | Faster generation with 8 steps. |
| [ACE-Step 1.5 SFT](native/StepAssets.swift) | 7.71 GB | Preparing tracks ahead of time with 50 steps. |

Models install separately from the player. Turbo and SFT share files and use about 12.50 GB together. Allow 2.5 GB of free space beyond the download and extra room for runtime components. You can download multiple models in Settings while listening and switch when ready.

**LIVE playback**　The player queues complete tracks while you listen. You can seek, skip or press <kbd>⌘ L</kbd> to change the direction of the next song. If the queue runs out, playback pauses and resumes as soon as five seconds of music are ready. Compatible local Flash sessions can start from a streamed preview. Wait times vary with generation speed and the available tracks. Press Pause while waiting to cancel automatic playback.

**Upgrading**　If your previous model is unavailable, pick another or choose 先试听 (Preview). No replacement model starts or downloads automatically. Saved music, model files and paused ACE downloads stay on disk.

## Playback and preferences

| In the player | Action |
| --- | --- |
| Play or pause · Next track | <kbd>Space</kbd> · <kbd>⌘ →</kbd> |
| Add or remove a favorite | <kbd>⌘ D</kbd> saves the original recording of a local song. |
| Continue in this style | <kbd>⇧ ⌘ S</kbd> |
| Change upcoming music | Press <kbd>⌘ L</kbd> to type or click the microphone. Review the draft and press Return. Cancel discards it. |

In 设置 → 听歌画像 (Settings → Listening Profile), switch off 记忆 (Memory) to pause learning and personalization. Use × to forget one request. 清空记忆 (Clear Memory) removes preferences, learning history, requests and recent copies. Favorites and the generator library remain available.

## Security and permissions

**If macOS blocks the app, stop.** The build script uses an ad hoc signature. `codesign` checks integrity. It cannot establish Developer ID trust or replace Apple notarization. If macOS cannot verify the developer or check for malware, proceed only if you can verify the source and integrity of the app and accept the risk. In System Settings → Privacy & Security → Security, check the app name before selecting Open Anyway and confirming. [View Apple’s screenshot](https://cdsassets.apple.com/live/7WUAS350/images/macos/sequoia/macos-sequoia-system-settings-privacy-and-security-open-app-anyway.png). Cancel if the option is missing or if you are unsure. If the app is reported as damaged or harmful, do not run it. Follow the system prompt and keep macOS protections and quarantine intact. [Apple’s safety guide](https://support.apple.com/en-us/102445)

| Task | Access needed | If you decline |
| --- | --- | --- |
| Listening and typing | No Microphone, Speech Recognition or Accessibility access. Installation in your home folder does not require admin privileges. | Choose 先试听 and type with <kbd>⌘ L</kbd>. |
| Voice input | Clicking the microphone requests Speech Recognition first. If on-device Mandarin recognition is available, Microphone follows. | Keep typing if you decline either permission. |
| Reading a ZIP | macOS may ask whether Terminal or an assistant can access Downloads. | Use Finder. Full Disk Access and Screen Recording are unnecessary. |
| Assistant playback controls | Reading the player or pressing buttons needs Accessibility access for the terminal or assistant running the tool. This permits control of other apps. | Operate the player yourself. Only grant access to trusted tools and revoke it when done. |

To change a decision, open System Settings → Privacy &amp; Security, choose the permission and toggle access for the relevant app. [Apple’s privacy guide](https://support.apple.com/en-us/guide/mac-help/mchl211c911f/mac)

- [Voice input](native/VoiceInput.swift) requires on-device Mandarin recognition. Confirmed text can become part of listening memory. When using an online generator, review what you’re willing to share with the provider.
- Listening memory, recent copies, favorites, models and runtime files live primarily in `~/Library/Application Support/Suiting/`. Avoid deleting the entire folder to reset preferences.
- The [agent guide](https://freemusicai.net/llms-en.txt) and [machine-readable manifest](https://freemusicai.net/agent.json) are maintained separately. The CLI verifies a specific build. Stop on a checksum mismatch, an existing app conflict or a macOS block.

## Code map

| Entry points | Responsibility |
| --- | --- |
| [Player.swift](native/Player.swift) → [Deck.swift](native/Deck.swift) | SwiftUI window, menu bar controls, playback queue and transitions. |
| [GeneratorStore.swift](native/GeneratorStore.swift) → [LocalModels.swift](native/LocalModels.swift) | Model selection, shared files, parallel downloads and runtime state. |
| [FlashClient.swift](native/FlashClient.swift) → [FlashShelf.swift](native/FlashShelf.swift) | Communication with the local ACE service and storage of generated tracks. |
| [Direction.swift](native/Direction.swift) → [ListeningMemory.swift](native/ListeningMemory.swift) | Musical requests and preferences. [RecentLibrary](native/RecentLibrary.swift) and [FavoriteLibrary](native/FavoriteLibrary.swift) hold recent copies and favorites separately. |

## Tests and feedback

Run this offline regression from the repository root. It uses simulated downloads to exercise integrity checks, resuming, cancellation and concurrent transfers without a model or network connection.

```bash
tmp=$(mktemp -d)
swiftc -DSILENT_UI_TEST -swift-version 5 -target arm64-apple-macosx14.0 native/ModelDownload.swift native/tools/DownloadCheck.swift -o "$tmp/DownloadCheck"
"$tmp/DownloadCheck"
```

For a manual check, play for 10 seconds, pause for 10 seconds, then resume at the same position. Test prompt changes and track transitions separately in LIVE. See the [90 acceptance cases](TESTING.md) and [Swift checks](native/tools). Some need a real model, original artwork or another device. This regression covers only part of the release checklist.

The local source build was checked on macOS 27.2.1 with Apple Command Line Tools, Swift 6.4.2 and macOS SDK 27.2. The deployment target is macOS 14. Other toolchains have not been individually verified.

When [reporting an issue](https://github.com/songyancui/suiting/issues), include macOS version, chip, model, steps and expected behavior. Remove personal audio, login URLs, credentials and sensitive logs. You can also email [songyancui@gmail.com](mailto:songyancui@gmail.com).

## Components and licensing

The standard build includes the three ACE models listed above as optional downloads. The [experimental code and attribution](native/Resources/Magenta/NOTICE.txt) stay in the source tree and are excluded from the standard app. The repository currently has no project-level LICENSE file. Review the applicable terms for code, weights, dependencies, generated content and online services separately.
