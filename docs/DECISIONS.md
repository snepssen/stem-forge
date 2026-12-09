# Decisions

Every architecture choice in Stem Forge, what it was chosen over, and why.
Newest phase at the bottom of each section. Measurements quoted here come from
`sf-spike run`; the raw reports are reproducible with the commands in
[PHASE0.md](PHASE0.md).

---

## D1. What Voice Forge's Linux build actually is (Phase 0, 2026-12-09)

Inspected `voice-forge` at `3ed7b58` (main, level with origin).

| | Voice Forge |
|---|---|
| **Linux UI** | **GTK4 + libadwaita, called from Swift** (`linux/`), C API imported directly through a SwiftPM `systemLibrary` target (`CGtk`, pkg-config `gtk4 libadwaita-1`). No binding layer. GLib's main loop; work comes back to it through `g_idle_add`. |
| **Core** | The Mac app's Swift packages (`VoiceForgeCore`, `VoiceForgeTTS` from `../macos`), unchanged. One Swift core, a native window per platform. |
| **Electron** | `cross-platform/` (TypeScript + Electron) still exists and still ships the Windows/Linux releases, but the README says it **takes fixes and parity work only** and is retired once the GTK window passes the same fixtures on the Steam Deck and Mint. **So the Linux framework is not Electron**; the Electron build is the one being replaced. |
| **Toolchain** | Swift 6.4 on Ubuntu (CI: `ubuntu-latest`). `swiftLanguageModes: [.v5]` because GTK callbacks arrive on GLib's loop as C functions. |
| **Packaging** | Not AppImage, Flatpak or deb. CI (`.github/workflows/linux.yml`) builds a **relocatable tarball** (`voice-forge-linux.tar.gz`, ~101 MB): the stripped binary, SwiftPM resource bundles, `libonnxruntime.so`, and the Swift runtime libraries copied out of `ldd`. A launcher script (`bundle/voice-forge`) sets `LD_LIBRARY_PATH`, uses the system's GTK4/libadwaita if present, and otherwise **offers GNOME's Flatpak runtime** (`org.gnome.Platform`, installed `--user`, no root) and runs the binary inside it with `--socket=pulseaudio`. SteamOS takes that path. |
| **Audio output** | `GtkMediaFile`: the take is written to a temporary WAV and GTK (GStreamer underneath) plays the file. Fine for a finished TTS take; **no real-time callback**, so it cannot host a live DSP preview. |
| **Python / ffmpeg** | Neither. Voice Forge has no Python and no ffmpeg; ONNX Runtime is fetched (pinned, checksummed) into `~/.local/share/snepssen/onnxruntime/<ver>/` by voice-core's script. |
| **Licence** | **GPL-3.0-or-later** (it bundles espeak-ng). |

**Decision.** Stem Forge's Linux app is Swift + GTK4/libadwaita, structured
the way Voice Forge's is: one SwiftPM package, `CGtk` system-library target,
same main-loop pattern, same tarball-plus-launcher packaging with the Flatpak
runtime fallback (Phase 5).

**What is not reused, and why.** No code is copied from Voice Forge.
Voice Forge is GPL-3.0; Stem Forge is MIT. You hold the copyright to your own code and could
relicense it, but the scaffolding is ~60 lines of GTK glue. Rewriting it is
cheaper than keeping track of which lines came from a GPL file. The *structure*
is reused, not the text.

**One deviation: audio output.** Voice Forge's `GtkMediaFile` approach cannot do
a live preview. Linux playback here goes through **miniaudio** (see D4).

## D2. The shared DSP core is C++17 behind a C ABI (Phase 0)

Both front-ends are Swift, including the Linux one (D1). That decides it:

- **SwiftPM compiles C/C++ targets natively on macOS and Linux.** The core is an
  ordinary target (`Sources/SFCore`) in the same package; one `swift build`
  builds everything, with no second toolchain and no build-script glue.
- **Rust would need a second toolchain and a bridge.** Cargo can't be a SwiftPM
  target. It needs `cargo build` ahead of SwiftPM, a static library per triple,
  and `linkerSettings`/`unsafeFlags` or an artifact bundle to link it. That's
  extra moving parts on two platforms and in CI. (Rust isn't installed on
  this Mac either.) Rust's strengths, memory safety and never contracting FMAs
  by default, matter less here: the core does no parsing and no allocation on
  the audio path, and contraction is switched off explicitly (D3).
- **C ABI, not Swift–C++ interop.** The header (`sfcore.h`) is plain C. It binds
  to Swift, to Python's `ctypes` (so the worker can run the exact same
  processors when it measures codec damage in Phase 2), and to anything a
  future Windows front-end uses.
- C++ for the inside, for `std::` maths and RAII (the flush-to-zero guard), and
  nothing more: no exceptions across the boundary, no allocation in
  `sf_engine_render`.

## D3. Determinism: how "bit-identical" is guaranteed rather than hoped for (Phase 0)

The brief asks for preview ≡ export within −90 dBFS and identical hashes
across runs. The core is built to be exactly bit-identical:

1. **Every processor is a per-sample state machine.** No processor looks at the
   host's buffer size. The engine works in 512-frame internal chunks, but
   sums stems in index order one sample at a time, so chunking can't change
   the order of any addition. The live path (256 frames) and the export (8192)
   therefore compute the same thing. Tested at block sizes 1, 37, 256, 511,
   512, 513, 8192 (`blockSizeIndependence`).
2. **No FMA contraction, no fast-math.** `-ffp-contract=off -fno-fast-math` on the
   core target, plus `#pragma STDC FP_CONTRACT OFF` in every core file, so a
   different compiler default can't silently fuse `a*b+c`.
3. **The core owns the floating-point environment.** `sf_engine_render` sets
   flush-to-zero (FPCR.FZ on arm64, MXCSR FTZ|DAZ on x86-64) on entry and
   restores it on exit. The audio thread and an export thread can start in
   different modes; the arithmetic inside is the same.
4. **Double precision inside, float at the edges.** Filters, detectors and the
   mix bus are `double`; stems in and the mix out are `float`.
5. **Unity is exactly 1.0.** Phase 0's first test failed here, and it matters for Phase 1:
   `cos(π/4)·√2` is `1.0000000000000002`, and a one-pole smoother written as
   `c·y + (1−c)·t` does not stay exactly on its target. Centre pan is now
   special-cased, and the smoother is `t + c·(y − t)`. A bypassed mix is now
   the bit-exact sum of its stems (`bypassedChainIsTheExactSum`), so the
   residual-stem null test in Phase 1 can actually be exact.
6. **Quantisation lives in the core** (`sf_quantize_s24le_interleaved`: round half
   away from zero, clamp), so both platforms write the same 24-bit bytes.
   No dither at 24-bit for now. When dither is added (Phase 5, 16-bit exports),
   it'll use a seeded PRNG, so it stays deterministic.

**Measured:** live capture = offline render = offline render at 37-frame blocks,
bit for bit, on macOS and on Linux. **The macOS (arm64) and Linux (arm64) renders
have the same SHA-256** (`bca51227…adad`). Apple's libm and glibc happened to
agree on every `pow`/`log10`/`exp`/`sin`/`cos` this chain calls. That's
observed, not guaranteed: x86-64 Linux, or a different libm, may differ in the
last bit. Cross-platform identity isn't in the brief (only "sound identical",
which this exceeds by ~200 dB), so no work goes into it unless you want it.
If you do, the fix is our own `exp`/`log` in the core.

**Parameter changes during playback** (Phase 4) break live ≡ export unless the
export sees the same changes at the same samples. The plan: a lock-free queue
of parameter events stamped with the sample position they apply at. The engine
applies them per sample, and the project file stores the final settings, which is
what an export renders. The A/B null test compares an export with a preview
played *after* the last change.

## D4. Live audio output (Phase 0)

| | macOS | Linux |
|---|---|---|
| API | AVAudioEngine; an `AVAudioSourceNode` calls `sf_engine_render` | **miniaudio 0.11.21** (public domain / MIT-0, vendored, SHA-256 `6b202971…c9`), device thread calls `sf_engine_render` |
| Buffer | `kAudioDevicePropertyBufferFrameSize = 256` on the output unit | `periodSizeInFrames = 256`, 2 periods, **fixed-size callbacks** |
| Glitch signal | per-call render time vs. its own budget **and** Core Audio's `kAudioDeviceProcessorOverload` | per-call render time vs. budget (miniaudio doesn't surface PulseAudio underflows) |

- The render block is two pointer reads and one C call: no allocation, no locks.
- **Muting for automated runs** zeroes the buffer *after* the core has rendered
  and captured. AVAudioEngine stops pulling a source whose mixer volume is 0,
  which is the first thing the spike tripped over.
- **Fixed-size callbacks on Linux.** With variable callbacks, PulseAudio asked
  for 66–192-frame scraps. That shrinks the budget for each call to 1.4 ms, and
  a VM's scheduling jitter broke it twice in 20 s. With miniaudio buffering
  to exactly 256, the core sees what it sees on the Mac.
- **Why not PortAudio, RtAudio or cubeb?** PortAudio and RtAudio would work (MIT-style)
  but are larger and need a build system. cubeb is ISC, but it comes from Mozilla's tree.
  miniaudio is one file, compiles as an ordinary SwiftPM C target, and
  `dlopen`s the system's PulseAudio/ALSA/JACK client libraries at run time
  instead of linking them.

## D5. Licences: one question for you (Phase 0)

The brief says MIT/BSD/Apache/zlib only, no GPL/LGPL. Three facts collide with
a literal reading:

1. **GTK4 and libadwaita are LGPL-2.1+**, and the brief also says to use Voice
   Forge's framework, which is GTK.
2. **On Linux, miniaudio talks to the audio system through libpulse / libasound**
   (LGPL-2.1), loaded with `dlopen` at run time. glibc itself is LGPL.
3. **Homebrew's ffmpeg on this Mac is `--enable-gpl --enable-version3`** (GPL-3).

**Proposed rule** (please confirm or overrule):
*Stem Forge's own code and everything it compiles in or bundles is
MIT/BSD/Apache/zlib/ISC/MIT-0/public domain. LGPL libraries that are part of
the operating system or its desktop runtime (glibc, GTK4, libadwaita,
libpulse, libasound) may be linked dynamically, or `dlopen`ed, and are never
bundled. That's the same carve-out as ffmpeg, which is only ever an external
process.* Under this rule, the Linux tarball ships no GTK (Voice Forge's doesn't
either: it uses the system's, or GNOME's Flatpak runtime).

For ffmpeg (Phase 2) the plan is to **use the user's own ffmpeg** (PATH, or a
path set in Settings), called as a process. If none is found, codec preview is
switched off. Nothing is bundled, so its licence never becomes ours. For AAC
there's also a no-ffmpeg route: macOS's own AudioToolbox AAC encoder. Opus has
`libopus` (BSD), which could later be bundled as an encoder.

Current dependency inventory: **miniaudio** (public domain / MIT-0). That's all.
SFCore, the WAV reader/writer, SHA-256 and the worker protocol are ours.
Swift's runtime (Apache-2.0 + runtime exception) and ICU (Unicode licence) ship
in the Linux tarball, as in Voice Forge.

## D6. The worker process (Phase 0)

- **Python, as a separate process, one JSON object per line** over
  stdin/stdout; stderr is for logs only. Requests carry an `id`; the worker
  may send any number of `{"id", "event": "progress"}` lines before the
  `result` or `error`. It's started with `python -E -s` so `PYTHON*` variables and
  user site-packages can't change its behaviour.
- **Why Python and not ONNX Runtime from Swift:** UVR5's model zoo, `audio-separator`
  (MIT) and htdemucs all live in Python, and the brief puts analysis there too.
  A crash or OOM in separation then kills the worker, not the app.
- **Phase 0 runtime:** whatever `python3` the machine has (Homebrew's 3.15 here,
  Ubuntu's 3.12 in the Linux container). Stdlib only so far.
- **Shipping runtime (Phase 1, to decide then):** a pinned
  `python-build-standalone` CPython (PSF/BSD) plus a locked wheel set in the
  app's own folder, built with `uv` at build time. No `pip` at run time and no
  network. Python 3.15 is too new for torch/onnxruntime wheels, so the pin will be
  3.12 or 3.13.

## D7. Repository layout (Phase 0)

```
Package.swift            one package; platform targets behind #if os(...)
Sources/SFCore/          C++ DSP core, C ABI (include/sfcore.h)
Sources/StemForgeKit/    Swift: Mixer, WAV I/O, SHA-256, worker client, live output, spike
Sources/StemForgeMac/    SwiftUI window (macOS only)
Sources/StemForgeGTK/    GTK4 + libadwaita window (Linux only)
Sources/CGtk/            GTK system-library module (Linux only)
Sources/CMiniaudio/      miniaudio + sf_live.c (Linux only)
Sources/sf-spike/        headless measurements, both platforms
worker/                  Python worker
scripts/                 build-mac.sh, linux-dev/ (container for the Linux spike)
```
