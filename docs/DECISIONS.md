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

**Approved 2026-12-09** as proposed below.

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

## D8. Worker dependencies, and what was left out (Phase 1)

- **Pinned set** (`worker/requirements.in` → hashed lockfiles): torch 2.15
  (BSD-3), numpy, scipy (BSD), einops (MIT), rotary-embedding-torch (MIT),
  beartype (MIT), PyYAML (MIT), packaging (Apache/BSD), and their
  dependencies, all BSD/MIT/Apache/PSF. Python 3.12 in `worker/.venv`, built
  by `scripts/setup-worker.sh`. Installing is a developer/build step; the app
  never runs `pip` and never installs anything.
- **Linux uses PyTorch's CPU-only build** (`requirements-linux-*.lock`). The
  default PyPI wheels on Linux pull in NVIDIA's CUDA runtime (`nvidia-*`,
  `cuda-toolkit`), which is under NVIDIA's own licence, not a permissive one.
  GPU separation on Linux would need your OK first.
- **Left out on purpose:** the `audio-separator` package (pulls in `diffq`,
  CC BY-NC 4.0, and `pydub`/`requests`), `librosa` (pulls in `soxr`, LGPL),
  `soundfile` (`libsndfile`, LGPL), `requests`, `tqdm`. WAV reading/writing,
  Slaney mel filters and resampling (scipy `resample_poly`) are our own code.
- **Vendored architecture code** (`worker/stemforge_worker/arch/`): the
  BS-/Mel-RoFormer, MDX23C (TFC-TDF v3) and HT-Demucs model definitions from
  the `audio-separator` 0.49.1 sdist (MIT; sha256 `df52cb60…ba85`), which in
  turn carry Demucs (MIT) and lucidrains' RoFormer code (MIT). Imports made
  relative, `librosa` replaced by our mel filters, `julius` (only used by
  Demucs v1–v3) replaced by a stub that raises. Licence kept beside it.
- **One thing to know:** Linux torch wheels bundle `libgomp` (GCC's OpenMP
  runtime, GPL-3 with the GCC Runtime Library Exception, which allows use
  from non-GPL code). It's part of the toolchain in the same way as the
  OS libraries D5 covers; I'm noting it rather than treating it as a new
  dependency.

## D9. Models: never bundled, pinned, loaded safely (Phase 1)

- `models.json` pins every file by size and SHA-256, with its licence and a
  note; `MODELS.md` is generated from it. A file that doesn't match is
  refused whether it was downloaded or imported.
- **Getting models:** *Import from UVR5* looks in the usual UVR5 install
  folders (plus any folder you pick) by file name, checks the hash and copies
  (`.part` + rename). *Download…* is the one network action: a confirmation
  names the hosts, size and licence first. `download.py` is the only module
  that imports `urllib`, and only the `download_model` request loads it.
- **Store:** `~/Library/Application Support/Stem Forge/models` (macOS),
  `$XDG_DATA_HOME/stem-forge/models` (Linux); `STEMFORGE_MODELS` overrides.
  A `.verified` stamp (size, mtime, hash) saves re-hashing 600 MB files on
  every start.
- **Safe loading:** checkpoints are opened with `torch.load(weights_only=True)`,
  so a model file can't run code. HT-Demucs checkpoints pickle their class
  and arguments, so exactly those globals are allow-listed (the vendored
  `HTDemucs` class, `Fraction`, numpy dtypes). YAML configs go through a
  `SafeLoader` that additionally accepts only `!!python/tuple`.
- **Defaults:** pass 1 MDX23C InstVoc HQ, pass 2 HT-Demucs 6-stem, since
  D14's measurements on Suno material (at first: BS-RoFormer and the 4-stem
  HT-Demucs).
  Mel-RoFormer (Kim) is offered but not default because its upstream
  repository is tagged GPL-3.0. Every model is flagged in some way; see
  MODELS.md.

## D10. Separation: two passes, deterministic, cached (Phase 1)

- **Rates:** the models are trained at 44.1 kHz. A 48 kHz song is resampled
  to 44.1 kHz (polyphase, float64), separated, and the stems resampled back
  and trimmed/padded to the exact original length.
- **Pass 1** gives vocals; instrumental = mix − vocals (float64). **Pass 2**
  runs HT-Demucs on the instrumental. Its own "vocals" output (what pass 1 left
  behind: harmonies, doubles, bleed) is kept as `instrumental_vocals` and
  goes to Backing Vocals.
- **Chunking** is fixed: RoFormer/MDX23C chunks from the model config with
  overlap 2 (half-overlapping, triangular-faded, reflect-padded edges);
  HT-Demucs its own segment with 25 % overlap. No random shifts. On this M1
  with overlap 2, BS-RoFormer runs at 0.26× real time on the GPU ("Now or
  Later", 3:38: pass 1 846 s, pass 2 35 s); MDX23C runs at 1.1× real time
  (measured in D14). The model is a setting. A re-run with the same settings is a
  cache hit and takes seconds.
- **Determinism:** eval mode, `use_deterministic_algorithms`, fixed thread
  count on CPU. Measured: each architecture's forward pass repeats
  bit-identically on MPS (BS-RoFormer, MDX23C, HT-Demucs) and on CPU (MDX23C,
  HT-Demucs); the whole pipeline (default models, MPS, 30 s of "Now or
  Later", empty cache both times) produced bit-identical raw outputs and
  stems twice. MPS and CPU run different float32 kernels and aren't expected
  to match each other, so **the device is part of the cache key** and of the
  project's settings: "same input + settings → same output" holds per device.
- **Cache:** `<project>/cache/separation/<key>/` holds the raw stems as
  32-bit float WAVs plus a manifest. The key is a hash of the decoded audio,
  rate, model ids and file hashes, overlaps, device and a pipeline version.
  A re-run checks each cached file's hash and skips both passes.

## D11. Stem cleanup (Phase 1)

One code path for both modes, in the worker (`cleanup.py`), every decision
written as a plain-language line in the project's log.

- **Groups:** by name first (Suno's names, Demucs's names), by content when a
  name says nothing (> 60 % of energy below 120 Hz → Bass, else
  Melodic/Other).
- **Empty:** a stem is dropped if fewer than 1 % of its 100 ms frames are above
  −55 dBFS. What it holds stays in the residual, so nothing is lost.
- **Bleed:** pairs are checked quietest-first. A stem whose full-band
  correlation with a louder stem is ≥ 0.5, or which has ≥ 85 % of its energy
  in one band where it correlates ≥ 0.5 with a stem that has more energy there,
  is merged into that stem's group. Correlation is computed from
  non-overlapping 8192-point spectra, which makes the energies exact.
- **Residual = original − Σ kept groups**, in float64, stored as float32.
  Then Σ groups + residual equals the original to float32 precision; the null
  test checks it through the DSP core (D12). Thresholds are named constants
  in one place, logged with each project, for Phase 2 to tune.
- **Mode B and Suno's master:** Suno's stems are rendered apart from its
  mastered mix: on two album tracks they correlate 0.95 with it, and they sum
  1–2 dB louder with peaks above 0 dBFS. With the master given as the
  original, the residual is −7 to −9 dB relative, a large part of the sound.
  So the original is optional: without it the stems are the song, the
  residual is silent, and the reference for the null test is their sum
  (saved as `reference.wav`).

## D12. Projects and the null test (Phase 1)

- **Folder:** `<song> (Stem Forge)/` next to the source, or inside a folder
  you choose. Inputs are only read. Inside: `project.json` (format version,
  app version, input path and audio hash, mode, settings, stems, the full
  decision log, the null result, and the worker's complete answer),
  `stems/*.wav` (32-bit float), `cache/`, and `reference.wav` when needed.
- **Null test:** every stem's parameters at defaults (no EQ, no compressor,
  0 dB, centre), rendered offline by the same core that plays live, compared
  with the original: pass at ≤ −90 dBFS peak. It runs at the end of every
  build and is stored in the project. On the real tracks so far it's
  bit-identical. `swift test` runs it on synthetic material with an empty
  stem and a bleed stem.
- **Live parameter changes:** `sf_engine_set_stem_params` now posts to a
  per-stem seqlock mailbox; the audio thread takes new parameters at the start
  of a render call (or on reset) and never waits. Offline renders set
  parameters before rendering, so determinism is unchanged.

## D13. Phase 1 packaging (dev build)

The `.app` carries the worker's code and a link to this checkout's
`worker/.venv`. A self-contained runtime (python-build-standalone + the
locked wheels inside the bundle, ~1 GB with torch) is still open, and it's
Phase 5's to settle.

## D14. The component manager (Mac)

- **What it is.** Stem Forge's code is MIT and ships no models and no
  ffmpeg. Each of those has its own licence, so a Components window (a
  native split view, opened from the toolbar or the Window menu) shows them
  with their licences, how open they are, and how they compare, and the user
  activates one model per step. It opens by itself on the first launch and on
  any launch where a chosen model is missing.
- **Layout:** the sidebar holds four coloured cards: Vocals (step 1),
  Instrumentals (step 2), Tools (ffmpeg), Runtime. A card shows what is in
  use and flags a waiting update. Vocals and Instrumentals open a page with a
  comparison chart (Swift Charts, part of macOS: quality in dB and speed,
  each labelled with which way is better) and one card per model with its
  scores, licence, openness, details and the actions **Activate**,
  **Download**, **Update** and **Delete**. Delete moves the files to the
  Trash after a confirmation whose destructive button is not the default;
  the model in use can't be deleted.
- **Defaults changed** on the measurements below to MDX23C (step 1) and
  HT-Demucs 6-stem (step 2). A 30 s excerpt of "Now or Later" separates in
  45 s on the M1; the 6-stem model's guitar joins Melodic/Other, its empty
  piano stem is dropped, and the null test passes (−174.6 dBFS).
- **Licence classes**, each a coloured badge whose text always says the
  terms: *permissive*, *permissive with a training-data caveat* (HT-Demucs:
  MIT, trained partly on research-only MUSDB18-HQ), *no licence published*
  (BS-RoFormer, MDX23C: all rights reserved by default), *copyleft*
  (Kim's Mel-RoFormer: GPL-3.0 tag), *non-commercial*. The explanations live
  in `models.json` beside the models, so MODELS.md and the app say the same.
- **Openness:** *open source* (code, training code and weights under an
  open licence: HT-Demucs) or *open weights* (weights published, licence
  missing or restrictive, training data unpublished: the RoFormers, MDX23C).
  None of the models is closed; a closed model would need a network service,
  which Stem Forge does not use.
- **Faster, better: measured, not quoted.** Published SDR figures come from
  different test sets and cannot be compared. `scripts/bench-models.py`
  instead sums Suno's own stems into a mix (so the truth is exact), separates
  an excerpt with every installed model at the app's settings, and scores
  SDR against the stems: vocals for step 1, drums/bass/other on the true
  instrumental for step 2; speed after an untimed warm-up. Results go to
  `benchmarks.json`, which the app and MODELS.md read. On this M1, 3 songs ×
  30 s:

  | Model | Speed | Separation |
  |---|---|---|
  | BS-RoFormer | 0.23× real time | vocals 12.3 dB |
  | MDX23C | 1.12× | vocals 12.6 dB |
  | HT-Demucs 4 stems | 6.0× | drums 19.0, bass 7.8, other 4.9 dB |
  | HT-Demucs 6 stems | 4.6× | drums 19.7, bass 9.4, other 6.4 dB |

  So on Suno material MDX23C separates vocals as well as BS-RoFormer at about
  5× the speed, and the 6-stem HT-Demucs beats the 4-stem one on every stem
  for a 1.3× slowdown. The list tags *Fastest* (≥ 1.15× ahead) and *Best
  separation* (≥ 0.3 dB ahead); smaller gaps read "same". The first run used
  each config's own overlap (8 for MDX23C) and was 4× slower than the app;
  the benchmark now uses the app's overlap 2.
- **ffmpeg** is listed as an optional tool. Stem Forge finds the user's copy
  (Homebrew, MacPorts, `$PATH`, or one the user picks), runs `ffmpeg
  -version`, and reads the licence of that build from its configure flags:
  LGPL by default, GPL with `--enable-gpl` (v3 with `--enable-version3`),
  non-redistributable with `--enable-nonfree`. This Mac's Homebrew build is
  GPL-3.0-or-later. Phase 2 uses it for codec damage (D16), Phase 3 for the codec check, including MP3 through LAME (D17).
- **The separation runtime** (Python and the worker's packages) is shown as
  included, with the licence each package's own metadata declares; all are
  permissive (MIT, BSD, Apache-2.0, PSF, Zlib…), so bundling it in Phase 5
  keeps Stem Forge MIT.
- **Linux:** the worker side (licence classes, measurements, runtime
  licences) is shared; the GTK window still shows the Phase 1 model list and
  catches up when Linux gets its turn.

## D15. Model updates: a check at start (changes the no-network rule)

The brief allowed one network action, the user's own model download, and no
auto-update. On 2026-12-09 the user chose to add a model-list check at start
(asked first, as the brief requires; the alternatives were an offline check
or a check only on click).

- **What it does:** at each launch, if *Check for model updates at start* is
  on (Settings, on by default), one HTTPS GET fetches the published model
  list from the address in Settings. Nothing is sent but the request; the
  User-Agent is just "StemForge". The address is empty until Stem Forge has a
  public home (for example the repository's `models.json`), and with no
  address nothing is fetched. *2026-12-10:* the project has a home. With
  the user's OK the default is now
  `https://snepssen.github.io/stem-forge/model-list.json`, which the Pages
  workflow publishes from the worker's own `models.json`. A list with the
  same revision as the app's changes nothing. *Check Now* in the Components window does the
  same on demand. It never downloads a model: that still takes Download or
  Update, with the URL, size and licence shown first.
- **What is accepted:** the list must be schema 1 with a higher `revision`
  than the one in effect, at most 2 MB, and every entry must be something
  this build can run (known architecture and step), with each file pinned by
  size and SHA-256, a plain file name and an `https://` URL. Anything else is
  refused whole. HTTP is allowed only for localhost, for testing.
- **How an update lands:** the accepted list is kept beside the model store
  (`model-list.json`). A model whose pinned files changed keeps running on
  the files it has until the user presses Update, so a check at start never
  breaks a separation. Update downloads only the files that changed, then
  removes the previous version's files. New models appear as not installed.
- **Where it shows:** the toolbar's Components button gets a gold outline
  when a model in use has an update; the card and the model are outlined in
  gold too, and the sidebar says how many updates are waiting.
- **Code:** both network functions live in `download.py`, imported lazily
  only by the download and check methods; a separation still never loads
  networking. `worker/tests/test_updates.py` covers the check against a
  local server: acceptance, old-version-keeps-running, update-takes-over, and
  refusal of bad lists. Tested in the app with a local server: gold outline,
  update size (800 bytes: only the changed file), status line.

## D16. The analysis engine (Phase 2)

- **Where it runs:** in the worker, in numpy and scipy (both BSD, already
  in the lockfile; no new dependency). The brief puts analysis there, the
  same code serves the Mac app, Linux and the CLI, and STFTs, YIN and
  filters are easier to get right in numpy than in the C++ core. The core
  stays the one place where audio is *processed*.
- **Own code, not ffmpeg's meters.** media-preflight (MIT, same author)
  measures through ffmpeg's `ebur128`/`astats` filters. That can't serve here:
  ffmpeg is optional, the analysis needs every stem per band per 100 ms (the
  filters give whole-signal loudness), and its numbers would change with the
  user's ffmpeg build. Its ebur128 parsing is reused the other way round, as
  an independent reference: a test checks our loudness, loudness range and
  true peak against ffmpeg's to its 0.1 rounding.
- **Loudness:** BS.1770-4 K-weighting re-derived from the analogue
  prototypes for any sample rate (exactly the standard's coefficients at
  48 kHz), gating per EBU R 128, LRA per EBU Tech 3342, true peak by 4×
  oversampling. Short-term loudness per frame uses a window *centred* on
  the frame, so it lines up with the sections; the Phase 4 meters will be
  trailing, as meters are.
- **One file per project:** `analysis.json` (2–3 MB for a 4–5 minute song,
  all numbers rounded) beside `project.json`, which records its key.
- **Deterministic and cached:** float64 throughout, no randomness, rounded
  output: byte-identical run to run. The key is a hash of the stems'
  SHA-256s, the thresholds, the ffmpeg version, and the analysis code
  itself, so a change to how anything is measured makes old results stale.
  A project with an up-to-date analysis opens without re-measuring.
- **Thresholds in one place** (`analysis.py`, `T`), written into every
  analysis file, so each figure can be explained.
- **Codec damage** runs the user's ffmpeg as a separate program (D5): native
  AAC at 128 kbit/s and libopus at 160 kbit/s, `-bitexact`, one thread,
  decoded back to the project's rate and aligned by cross-correlation.
  Spectral comparisons use magnitudes, so a sub-sample shift from Opus's
  48 kHz resampling doesn't read as damage. Pre-echo is measured against
  each hit's own level, so hits out of silence (where it is worst) count.
- **What it took to make the numbers honest** (each now a test): activity is
  smoothed in power, not in dB, because digital silence between drum hits
  drags a dB average to the floor; a kick's decay bump within 200 ms of a
  louder hit is not a second kick; short collisions are kept in the masking
  map (a kick against the bass lasts one hit); section edges are snapped back
  from the 2 s smoothing to the real frame.

## D17. The auto-mix (Phase 3)

- **Where things live:** the processors are in the C++ core (one
  implementation for preview and export, as D2). The rules are Swift in
  StemForgeKit (`AutoMix.swift`), so the Mac app, the GTK app and the CLI
  run the same ones. What the rules can't predict is measured: renders go
  through the core, and the worker measures them with the analysis
  engine's own code (`measure_audio`).
- **New processors** (all per-sample, double precision, block-size
  independent; a test renders the full chain in blocks of 1 to 8192 frames
  and compares the bits):
  - mono below a frequency: the side signal through a 4th-order high-pass;
  - dynamic bands: a bell that dips (`x + (g−1)·bandpass(x)`, cheap and
    click-free because only a gain moves), or a whole-stem duck. Keyed by
    the stem itself or by another stem's *source*, so the key never depends
    on the order stems are processed in;
  - psychoacoustic bass: the low band, normalised by its envelope, through
    Chebyshev T2/T3, so it gives clean 2nd and 3rd harmonics at any level.
    Only the band below the cutoff is shaped, so nothing aliases;
  - transient shaper: two envelope followers, attack lifted by their
    difference in dB, capped;
  - master: EQ, glue compressor, drive, and a true-peak limiter. Peaks
    between samples are found by 4× interpolation (32-tap-per-phase
    windowed sinc). The gain is the minimum of what the next 2 ms need,
    averaged over 2 ms, which provably never exceeds what any peak needs;
    then a release. Checked against the worker's independent meter: the
    ceiling holds to 0.01 dB.
- **Latency:** the limiter delays by ~2 ms. The engine primes that delay on
  every reset, so the output stays sample-aligned with the stems, the
  bypassed mix is still bit-identical to their sum (the Phase 1 null test
  passes unchanged), and A/B never shifts.
- **Monitor gain:** a gain after the master for listening only (matched
  A/B now, monitor curves in Phase 4); every render that is kept sets it to
  0 dB.
- **Loudness:** BS.1770 / R 128 measurement is also in the core
  (`sf_measure_loudness`), so the loudness search needs no files; it reads
  the EBU reference tone exactly and agrees with the worker. The search is
  a secant on the drive. When a target is out of reach (more drive only
  adds limiting), it tries a 40 ms release once, then stops at the least
  drive that gets within 0.1 LU of the plateau and says so, rather than
  clip.
- **Profiles are JSON** (`Sources/StemForgeKit/Profiles`, user files in
  Application Support override by id): target, ceiling, explanation, and
  the codecs to check against (`aac_128`, `opus_160`, `mp3_320`; empty
  means lossless). Built in: YouTube and Streaming (−14 LUFS, −1 dBTP), Car
  / Loud (−9), MP3 320 (−12), Audiophile (−18, −0.5 dBTP, no codec check),
  Custom (−12). The built-in folder is found by hand, not through
  Bundle.module, which stops the program when its bundle isn't where the
  toolchain expects.
- **Codec check:** a 30 s excerpt from the middle of the longest Full
  section is rendered with and without the treble and attack moves and
  encoded with the profile's codecs. If codec noise rises by more than
  0.5 dB, or pre-echo by more than 5 points, the moves are halved (and then
  dropped). The post-encode peaks are reported.
- **Album mode:** each track keeps its own stem rules; the master tilt
  steers every track to the album's mean spectral slope (150 Hz–6 kHz),
  and every track gets the same loudness target.
- **Deterministic:** two runs give byte-identical `mix.json` and renders.
- **The rules' fixed numbers** (in `AutoMix.rules`, each stated in its log
  line): bass high-pass 28 Hz, mono below 120 Hz, harmonics `0.5 × low
  share × (0.5 + 0.5 × sub share)` capped at 0.5 (0.25 on drums), the kick
  duck when ≥ 5 % of kicks collide (2–5 dB), low-mid and 1–5 kHz dips when
  a pair collides ≥ 10 % of the time, the transient amount `(15 − crest
  dB)/8`, the vocal high-pass at 0.7 × the lowest sustained note, the
  de-esser threshold at the vocal's 90th-percentile 6–12 kHz level + 6 dB,
  a target slope of −4 dB/octave, the glue at about 1 dB average reduction.
  First choices from three Suno songs; your listening should tune them.

## D18. The preview and the tuning desk (Phase 4)

- **One engine, two paths.** The core gets a listening section that runs
  only in `sf_engine_render` (live playback). `sf_engine_render_export`
  stops before it, and every file Stem Forge writes is made through the
  export path. The listening section therefore can't reach a file, and the
  export can't depend on what you are listening to. It holds:
  - three sources, crossfaded over 15 ms, each at its own matched gain:
    **Processed**; **Original**, the raw stem sum at the same position,
    following mute and solo; and **Alt**, a buffer the host hands in (the
    codec round-trip);
  - the playback simulation: a mono fold, up to 8 EQ bands and a level.
- **Preview against export:** the live path's processed signal is
  captured before the listening section and compared with the export
  render. It is bit-identical, not just within the brief's −90 dBFS. A
  unit test checks this on synthetic stems in odd block sizes, and
  `stemforge preview-null` checks it on a real project with a simulation
  and a matched gain on. All three songs passed.
- **Live meters in the core**, published to the UI every 100 ms through a
  seqlock (no locks, no allocation on the audio thread):
  - momentary and short-term LUFS (BS.1770 K-weighting, shared with the
    offline meter);
  - integrated, computed off the audio thread from 400 ms blocks with the
    −70 / −10 gates;
  - true peak (4× oversampled) and its maximum;
  - correlation over 400 ms;
  - glue and limiter reduction;
  - every stem's peak after its fader.

  A test checks the live values against the offline measurement.
- **Spectrum tap:** the core keeps the last 16384 samples before and after
  the selected stem's processing (for the master: the raw sum, and the
  master's output). The app takes a Hann-windowed FFT at 15 frames a
  second, only while the Mix tab shows. The EQ graph draws the processed
  spectrum filled, the original as a dashed ghost, and the EQ's exact RBJ
  response on top.
- **Re-measuring while you tune:** each change is applied to the engine at
  once. 0.6 s after the last change, the mix is saved to `mix.json` and
  measured in the background:
  - **FastRender** splits the song into chunks and renders them in
    parallel on clones of the mixer, each with 3 s of preroll so the
    compressors and envelopes have settled. That is an approximation (a
    very long release could differ at a chunk boundary), so the figures
    shown while you tune are previews. Export (Phase 5) renders in one
    pass.
  - **Hold the loudness at the target** (on by default) re-fits the drive
    after each change with the same secant-and-plateau search as the
    auto-mix (`LoudnessFit`). Off, the drive is yours.
- **A/B is always matched**, as in Phase 3. The louder side is turned down
  to the quieter one's integrated loudness, so a version can't win by
  being louder; the caption says by how much. The codec version is matched
  like Processed.
- **Codec preview:** the processed master is rendered (FastRender), handed
  to the worker, and encoded and decoded by **your** ffmpeg (AAC 128k, Opus
  160k, MP3 320k). The worker trims the decoder's delay, so it lines up
  sample for sample, and the result plays as the Alt source. After an edit
  it is marked out of date; Encode Again makes a new one. There's no
  network and no new dependency.
- **Playback simulations are approximations**, made from published
  measurements and common sense, not from measured devices. Each is a
  short EQ: Car Cabin, Phone Speaker (mono, band-limited to about
  500 Hz–9 kHz), Laptop, Bluetooth Box (mono), Earbuds. They are only
  heard, never exported; the preview-null runs with Phone Speaker on to
  prove it.
- **Presets are JSON**, like profiles:
  - built in (`Sources/StemForgeKit/Presets/{stem,master}`): Car, Small
    Speaker, YouTube, Hi-Fi, Club;
  - your own in Application Support, which you can save from the desk.
  - A stem preset has a variant per stem kind (bass, drums, vocals, other)
    and keeps the fader and pan.
  - A master preset carries a loudness profile id and keeps the glue's
    fitted threshold.
  - A new **Club** profile (−8 LUFS, −0.5 dBTP, checked against MP3 320)
    backs the Club preset.
- **Mute and solo are for listening only** and are not saved. Every other
  change is undoable (coalesced per control within 1 s), and the decision
  log marks the lines whose control you changed. Auto-Mix Again asks first
  when you have tuned by hand. Back to the Auto-Mix restores one stem or
  the whole mix.
- **Mix by Hand** starts from a neutral mix (no auto-mix decisions) with
  the chosen target.

## D19. Export (Phase 5)

- **One pass of the export path.** The master and the stems come from one
  pass of `sf_engine_render_export` from frame 0, so there is no listening
  section, no chunking and no FastRender. That is the same path the
  Phase 4 preview-null compares the live preview against. The stems come
  out of a ring the core fills by absolute frame position (each stem
  after its chain, fader and pan). They are streamed to disk with the
  master, so memory holds one master, not every stem.
- **Master: 24-bit PCM at the song's own rate, with TPDF dither** (±1 LSB,
  two uniform values). The noise comes from a seeded xorshift64*, so the
  dither is deterministic. A file written in any number of pieces is the
  same bytes, and an export renders again identically. There is no
  resampling: Suno's 48 kHz stays 48 kHz. Dither at 24 bits is about
  −141 dBFS, inaudible either way; it is there so that quiet fades don't
  turn into quantisation patterns.
- **Stems: 32-bit float by default.** Before the master, a stem can go
  over 0 dBFS. On the synthetic test the stems peak at +9.8 dBFS, and
  24-bit would clip them. Float never clips, and the stems sum to the
  master's input (a test checks the sum against the master, with the
  master chain off, to −120 dBFS). 24-bit stems are an option. Every
  stem's peak is recorded, and a 24-bit stem that clips is reported.
  Muted stems are left out.
- **The YouTube-ready file** is "the same master" in the sense of the
  same mix. When the mix already targets −14 LUFS / −1 dBTP, it is a copy
  of the master. Otherwise only the master's drive and ceiling change,
  refitted to −14 LUFS: the fit uses FastRender, and is checked and
  corrected once on the one-pass render. A Car (−9 LUFS) master would
  otherwise be turned down 5 dB by YouTube with all its limiting kept.
- **The report** (`<title> - YouTube report.md`) predicts what YouTube
  does with the file:
  - the YouTube file is encoded to AAC 128k and Opus 160k with your
    ffmpeg (through the worker, as the codec preview is), decoded, and
    measured (BS.1770 loudness, true peak);
  - YouTube's normalisation is modelled as "turned down to −14 LUFS,
    never up".

  The report is the one output not covered by the bit-identical promise,
  because its figures depend on your ffmpeg's version (which it records).
  Without ffmpeg, the report says so and leaves the encodes out.
- **The project file** (`<title>.stemforge.json`) holds:
  - the app and core versions;
  - the project folder, both absolute and relative to the export, and
    its stems with their SHA-256;
  - how the stems were made (mode, separation settings, the worker's
    record of models and cleanup);
  - the whole mix plan (settings, target, decisions, before/after);
  - the analysis;
  - the export options and render spec;
  - every output with its SHA-256 and loudness.

  It is pretty-printed, except the analysis, which sits on one line
  (3 MB instead of 12). There are no timestamps, so two exports of the
  same mix are identical files, the project file included.
- **Reopening:** File > Open Project accepts the project file. It finds
  the project (next to the export, where it was, or where you point),
  checks the stems' hashes, and offers to bring back the exported mix
  (undoable) if the project's mix has changed since. If the core version
  differs, it says the render may differ. `stemforge rerender` renders an
  export again from its file and compares every reproducible file's
  SHA-256.
- **Replacing an export:** exporting into a folder that holds an earlier
  export removes the files that export listed, and nothing else.

## D20. Linux: the tarball, the launcher, and what matches across platforms

- **Packaging is Voice Forge's (D1): a relocatable tarball**,
  `stem-forge-<version>-linux-<arch>.tar.gz` (44 MB for x86_64), built by
  `scripts/linux/package.sh` in Docker. On a Mac, x86_64 builds through
  Rosetta in about a minute. The Swift runtime is linked statically
  (Apache-2.0), so the command-line tool needs only glibc and libstdc++.
  The window adds GTK 4, libadwaita and their stack, **never bundled** (D5).
- **The launcher** (`stem-forge`) runs the window with the system's GTK 4 and
  libadwaita when `ldd` finds them all. Otherwise it runs the same binary
  inside GNOME's Flatpak runtime (the newest installed `org.gnome.Platform`,
  46 or later), with the home folder, Wayland/X11, PulseAudio and the network
  (for the user's model download and the model-list check, D15). SteamOS
  takes that path: it has GTK 4 but no libadwaita. Nothing is installed by
  the launcher; if the runtime is missing it prints the one `flatpak
  install` line.
- **ffmpeg inside the runtime:** the runtime has its own `/usr/bin/ffmpeg`,
  which is not the user's. Inside Flatpak the search skips `/usr` and
  `/app`, and the launcher puts a shim first on `PATH` that runs the host's
  ffmpeg through `flatpak-spawn --host`. Components shows the shim's path
  and the host copy's version and licence.
- **The worker** needs Python 3.12 (the lockfiles are resolved for it);
  `scripts/setup-worker.sh` uses uv, which fetches 3.12, or a 3.12 already
  on the system, and otherwise says so instead of trying another version.
  uv's Python runs unchanged inside GNOME's runtime.
- **Desktop entry:** `install-desktop.sh` adds one for this user, pointing
  at the folder (`--remove` takes it out). The app id
  `net.snepssen.StemForge` matches its name, so the window gets its icon.

**Cross-platform output (D3 said "observed, not guaranteed"):** the same
export file (`Now or Later.stemforge.json`, 3:38, YouTube target) re-rendered
on three machines:

| | Master.wav SHA-256 |
|---|---|
| Linux aarch64 (Ubuntu 24.04, glibc 2.39) | `f8af2796…d543` |
| Linux x86_64 (SteamOS 3.11, glibc 2.44, Steam Deck) | `f8af2796…d543`, the same |
| macOS arm64 (M1) | differs: **one sample in 20.9 million, by 1 LSB** |

glibc gives the same results on both architectures; Apple's libm most likely differs
in the last bit of one `pow`/`exp` somewhere, and after the limiter that
rounds one 24-bit sample the other way (−138 dBFS). Each platform repeats
its own render bit for bit, so "same project → same bytes" holds per
platform, and `stemforge rerender` across the Mac/Linux line reports the master and
the YouTube file as different. Making it exact everywhere means our own `exp`/`log`/`pow` in
the core; not worth it for one LSB unless you want it.

**Separation on the Steam Deck's CPU** (30 s excerpt of "Now or Later",
default models, through the launcher and GNOME's runtime): pass 1 (MDX23C)
169 s, pass 2 (HT-Demucs 6-stem) 16 s, 3 min 20 s in all with the analysis;
null test −174.6 dBFS. That's 0.18× real time for pass 1, so a 3:38 song
takes about 20 minutes. The vocals differ from the aarch64 CPU run by
−129 dB (float32 kernels differ by architecture; the device and platform
are why the separation cache is per machine).

## D21. Installers, releases, Windows through WSL, and the icon

- **One-line installers, as Voice Forge's:** `install.sh` (macOS, Linux) and
  `install.ps1` (Windows). They take the latest GitHub release's build for the
  machine, refuse it unless it matches the release's `SHA256SUMS`, and need no
  sudo. The installers are separate programs the user runs; the app itself
  still never downloads anything except the user's own model download and the
  model-list check (D15). This rule is unchanged.
- **The worker's environment is built on the user's machine**, not shipped:
  PyTorch wheels are platform-specific and large, and the lockfile is already
  hashed. The installer asks first, then runs the bundled
  `setup-worker.sh --into <data>/worker-env` with a pinned uv (0.10.5, checked
  against a SHA-256 written in the script), with Python itself managed by uv
  under `<data>/python`. The environment sits beside the models, so updating
  the app keeps it. A stamp of the lockfile's checksum means an unchanged
  lockfile downloads nothing on a rerun. The app looks for
  `<data>/worker-env/bin/python` after a checkout's `worker/.venv`.
- **Linux without libadwaita** (SteamOS): the installer offers GNOME's
  Flatpak runtime, per user, from Flathub; the launcher (D20) already uses it.
- **Windows runs the Linux build in WSL 2.** A native Windows build would mean
  either bundling GTK and libadwaita (LGPL) next to the app, which D5 rules
  out, or a third window toolkit. WSL 2 with WSLg shows Linux windows and
  plays sound on Windows 11 and on Windows 10 with WSL from the Store; Ubuntu
  24.04 has libadwaita 1.5 as a system package, installed by apt inside that
  distribution, so nothing is bundled. `install.ps1` installs WSL (with an
  administrator prompt and a restart) if needed, installs the GTK packages,
  runs `install.sh` inside, and adds a Start-menu shortcut through `wslg.exe`.
  Separation runs on the CPU. **Untested:** nobody has run it on Windows. Its
  syntax was checked with PowerShell's parser only.
- **Releases:** `.github/workflows/release.yml` builds on each platform from a
  `v*` tag, runs `swift test` first, and attaches the Mac zip, the Linux
  tarballs (x86_64, aarch64) and `SHA256SUMS` to a **draft** release, which
  someone must publish by hand.
- **The icon** (`packaging/icon/stem-forge.svg`): one lime line, the finished
  song, splitting into six strands in the stem colours. `scripts/make-icons.sh`
  renders `AppIcon.icns` and a 256 px PNG; these are committed, so builds need
  no image tools. Linux ships the SVG and the PNG under `share/icons`;
  `install-desktop.sh` installs them, and the GTK window adds the folder's
  icons to its search path, so the icon shows in the GNOME runtime as well.
- **Tested:** `install.sh` on the Mac (an M1, app in /Applications, worker
  built, analysis through it) and on the Steam Deck (the runtime already
  present, worker built, analysis through it, the icon in the taskbar), both
  from a local release folder (`STEMFORGE_FROM`), because no release is
  published yet.

