# Phase 0 — results (2026-12-09)

Six synthetic stems (kick, bass, hats, snare, pad, lead; 20 s, 48 kHz, stereo,
32-bit float), each through 3–4 EQ bands and a compressor in the shared core,
summed with fader and pan. Generated once by `sf-spike gen` and fed unchanged
to both platforms. No Suno material was used yet.

## The three claims

| Claim | macOS (M1, macOS 27.2, AVAudioEngine) | Linux (Ubuntu 24.04 arm64, Swift 6.4, in Colima on the same M1) |
|---|---|---|
| **Live at 256 frames, glitch-free** | ✅ 3,752–3,754 callbacks of exactly 256 frames; mean render 0.07 ms, max 0.13–0.50 ms vs a 5.33 ms budget (1.3 % DSP load); **0 calls over budget, 0 Core Audio overloads**, three runs (CLI ×2, app window ×1) | ✅ PulseAudio null sink: 4 of 4 runs had **0 calls over budget** (256-frame fixed callbacks, mean 0.2–0.28 ms, max 1.9–4.2 ms). ⚠️ miniaudio's null device and the GTK window under xvfb each had **one** call over budget (19.5 ms with a 0.2 ms mean): the VM preempting an unprivileged thread. **Not yet measured on real Linux hardware** (see below). |
| **Offline nulls against live capture, ≤ −90 dBFS** | ✅ **bit-identical** (residual −∞ dBFS), as float and as 24-bit WAV | ✅ **bit-identical**, as float and as 24-bit WAV |
| **App ↔ worker, JSON back** | ✅ CLI and SwiftUI window; Python 3.15.1, start + hello 41 ms; the worker's peak readings of the exported WAV agree with Swift's to < 0.001 dB | ✅ CLI and GTK window; Python 3.12.3, 15–18 ms; peaks agree |

Beyond the brief:

- **Block-size independence:** offline at 8192-frame blocks equals offline at 37-frame blocks,
  bit for bit, on both platforms. Unit test covers 1, 37, 256, 511, 512, 513, 8192.
- **Determinism:** the same 24-bit render on both runs on macOS, and **the same on Linux**:
  SHA-256 `bca512275cb2aae5635e16729b4038909d5e5b13c536db78c06b2b9533e5adad`.
- **Bypassed chain = exact sum of stems** (needed for Phase 1's residual null test).
  This failed at first: centre pan was 1.0000000000000002, not 1. Fixed; see DECISIONS D3.
- Offline render speed: ~120× real time (macOS), ~95× (Linux VM), for 6 stems.

![The Phase 0 window on macOS](img/phase0-mac.jpg)

## What Phase 0 did **not** prove

1. **Glitch-free on real Linux hardware.** The container can't get real-time
   scheduling, and the two stalls it showed were preemption, not DSP cost.
   On a Steam Deck or Mint machine, run `scripts/linux-spike.sh` (three runs,
   speakers muted) and send me the three `report.json` files.
2. **x86-64.** All runs were arm64. A Steam Deck or Mint PC would cover that
   as well.
3. **Your default output is eqMac's virtual device.** Core Audio honoured the
   256-frame request there. The built-in speakers and interfaces were not tested.
4. **Windows:** not in scope yet.

## Reproduce

```bash
swift test
swift build -c release && .build/release/sf-spike gen .spike/stems
.build/release/sf-spike run .spike/stems .spike/out-mac     # add --audible to hear it
scripts/build-mac.sh && open "build/Stem Forge.app"       # Test Stems → Run Spike

# Linux, in a container (needs Docker/Colima):
docker build -t stemforge-linux-dev scripts/linux-dev
docker run --rm -v "$PWD":/src:ro -v "$PWD/.spike/stems":/stems:ro -v "$PWD/.spike/out-linux":/out \
  stemforge-linux-dev bash /src/scripts/linux-dev/run-spike.sh /stems /out
```

## Proposed stack

| Layer | macOS | Linux |
|---|---|---|
| UI | SwiftUI (native controls, HIG) | GTK4 + libadwaita from Swift, as Voice Forge |
| Live audio | AVAudioEngine, `AVAudioSourceNode` | miniaudio → PipeWire/PulseAudio/ALSA |
| DSP | **SFCore: C++17, C ABI, one implementation for preview and export** | same |
| Shared app logic | StemForgeKit (Swift) | same |
| Worker | Python process, JSON lines over stdio; pinned standalone CPython + locked wheels in Phase 1 | same |
| Codec preview | the user's own ffmpeg as an external process (none bundled), plus AudioToolbox AAC on macOS | user's ffmpeg |
| Packaging | `.app` from SwiftPM via `scripts/build-mac.sh`, ad-hoc signed | relocatable tarball + launcher with GNOME Flatpak runtime fallback, as Voice Forge |
