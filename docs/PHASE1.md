# Phase 1: input, separation, cleanup (2026-12-09)

A song comes in two ways and leaves as a project folder of cleaned-up stems
plus a residual, with every decision written down and the bypass null test run
through the DSP core.

- **Mode A**, one stereo WAV: pass 1 (BS-RoFormer by default) splits vocals
  from the instrumental; pass 2 (HT-Demucs 4-stem) splits the instrumental
  into drums, bass and other. Results are cached.
- **Mode B**, a folder of Suno stems: no separation. The original mix is
  optional (see the finding below).
- **Both** then go through the same cleanup: name → group, empty stems
  dropped, bleed merged, `residual = original − Σ kept groups`.

## Results on "Snow & Cake"

All on the M1 unless marked Linux (Ubuntu 24.04 arm64 in Colima, CPU only).
Originals were only read; projects went to the git-ignored `.spike/`.

| Song | Mode | Models / device | Time | Null test (limit −90 dBFS) |
|---|---|---|---|---|
| Now or Later (3:38) | A | BS-RoFormer + HT-Demucs, GPU | 883 s (pass 1 846 s); re-run from cache 4 s | ✅ −180.6 dBFS |
| Calm Before the Boom (4:34) | A | MDX23C + HT-Demucs, GPU | 290 s | ✅ −174.6 dBFS |
| It Smells Like Christmas (5:33) | A | MDX23C + HT-Demucs, GPU | 305 s | ✅ −174.6 dBFS |
| Cattle on the Loose | B, with master | — | 12 s | ✅ bit-identical |
| O Come, Save Me | B, with master | — | 17 s | ✅ bit-identical |
| Maybe One More | B, stems only, network denied | — | 21 s | ✅ bit-identical |
| Cattle on the Loose, O Come, Save Me | B, Linux CLI | — | 22–34 s | ✅ bit-identical |
| Now or Later | B, stems only, Linux GTK window (xvfb) | — | | ✅ bit-identical |
| Now or Later, 30 s excerpt | A, Linux | MDX23C + HT-Demucs, CPU | 271 s; re-run from cache 2 s | ✅ −186.6 dBFS |

- **Determinism:** the 30 s excerpt, separated twice from an empty cache with
  the default models on the GPU, gave bit-identical raw outputs and stems
  (SHA-256 per file compared). The device is part of the settings and the
  cache key (DECISIONS D10).
- **No network:** the CLI ran mode A and mode B under
  `sandbox-exec '(deny network*)'` and both passed. A download under the same
  sandbox fails at DNS, so the sandbox really blocks; the failed download
  leaves nothing behind. `download.py` is the only module that imports
  `urllib`, and only the Download action loads it.
- **Automated test:** `swift test` builds a mode B project from synthetic stems
  (one empty, one a bleed copy of the lead, a master with extra content)
  through the real worker. It checks the groups, the drop, the merge and the
  null. It passes on macOS and Linux.

![A mode A project on macOS](img/phase1-mac-project.jpg)

![The Components window: one model per step, licence and openness badges, measured speed and separation](img/components-mac.jpg)

## Findings you should know about

1. **Suno's stems don't sum to Suno's master.** On two songs the stems
   correlate 0.95 with the master, sum 1–2 dB louder, and peak above 0 dBFS
   (the master peaks at −4 dBFS). With the master as the original, the
   residual is −7 to −9 dB relative: a large part of the sound, mostly the
   master bus processing. The app therefore makes the original optional in
   mode B and explains why. Without it, the residual is silent.
2. **BS-RoFormer is slow on an M1:** 0.26× real time on the GPU, so about
   15 minutes for a 4-minute song. MDX23C is about 5× faster, and measured on
   Suno's own stems it separates vocals as well (see D14 and MODELS.md). A
   second build of the same song with the same settings is instant (cache).
3. **Linux is CPU-only for now**, because PyTorch's default Linux wheels pull
   in NVIDIA's CUDA runtime, which isn't under a permissive licence (D8). On
   CPU in the VM, MDX23C ran at about 0.12× real time, so a full song takes
   tens of minutes. GPU on Linux needs your decision.
4. **Every separation model carries a licence flag** (MODELS.md). BS-RoFormer
   and MDX23C have no licence upstream, the Kim Mel-RoFormer repository is
   tagged GPL-3.0, and HT-Demucs is MIT but was trained partly on a
   research-only dataset. None is bundled; each is downloaded or imported by
   the user.
5. **Mode A's residual sits around −34 to −37 dB** relative to the song: what
   HT-Demucs's four outputs don't account for. It's kept and plays with
   everything else, so nothing is lost.

## What Phase 1 did **not** do

- **No mixing decisions yet.** Bleed and empty-stem thresholds are first
  guesses, logged with every project; Phase 2's analysis will tune them.
- **The app bundle uses this checkout's Python environment** (D13). A
  self-contained runtime is Phase 5's job.
- **Real Linux hardware** is still untested (Phase 0's open item), as is
  Linux x86-64.

## Reproduce

```bash
scripts/setup-worker.sh                                   # worker/.venv from the lockfile
swift test                                                # includes the automated null test
swift build -c release --product stemforge
.build/release/stemforge import-models                    # from UVR5 (and any folders you name)
.build/release/stemforge build "<song>.wav" [--fast]      # mode A
.build/release/stemforge build "<song> Stems" [--original "<song>.wav"]   # mode B
scripts/build-mac.sh && open "build/Stem Forge.app"
```

Linux, in Colima (see `scripts/linux-dev/`):

```bash
docker build -t stemforge-linux-dev -f scripts/linux-dev/Dockerfile .
docker run --rm -v "$PWD":/src:ro -v "<stems>":/stems:ro -v "<mixes>":/mixes:ro \
  -v "<model store>":/models -v "$PWD/.spike/linux-out":/out stemforge-linux-dev \
  bash /src/scripts/linux-dev/run-phase1.sh
```
