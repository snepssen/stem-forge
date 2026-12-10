# Phase 5: export (2026-12-10)

File > Export… (⌘E, or the toolbar's share button) writes the finished
song:

- **Master:** 24-bit WAV at the song's own sample rate, TPDF-dithered.
- **Stems (optional):** each stem after its own processing, fader and
  pan, before the master. 32-bit float by default (never clips), or
  24-bit.
- **YouTube-ready file and report (optional):** the same mix with the
  master set for −14 LUFS / −1 dBTP, and a report of its predicted
  loudness and peaks after YouTube's AAC and Opus encodes, through your
  ffmpeg.
- **Project file** (`<title>.stemforge.json`): settings, analysis,
  models, versions and the SHA-256 of every input and output. Opening it
  brings the mix back, and it renders again to the same bytes.

```bash
.build/release/stemforge export "Song (Stem Forge)" --stems --youtube [--stem-format pcm24] [--out DIR]
.build/release/stemforge rerender "Song (Stem Forge export)/Song.stemforge.json"
```

![The export sheet when it's done: every file, its loudness, and the YouTube prediction](img/export-done.jpg)

## Results on the three Suno songs

| Song | Mix | Master | AAC 128k | Opus 160k | Export | Re-render |
|---|---|---|---|---|---|---|
| O Come, Save Me | YouTube | −14.0 LUFS, −1.0 dBTP | −14.1 LUFS, −0.2 dBTP | −14.0 LUFS, −0.4 dBTP | 27 s (6 float stems) | bit-identical |
| Now or Later | YouTube | −14.0, −1.0 | −14.2, −0.6 | −14.0, −0.6 | 20 s (6 × 24-bit stems) | bit-identical |
| Cattle on the Loose | YouTube | −14.0, −1.0 | −14.1, −0.3 | −14.0, −0.6 | 23 s (6 × 24-bit stems) | bit-identical |
| Cattle on the Loose | Car (−9) | −9.0, −1.0 | YouTube file −14.0 / −1.0 (drive +0.46 dB); after AAC −14.1, −0.6 | −14.0, −0.6 | 39 s | |

- **Same input, same output:** two exports in a row are identical, every
  file including the project file and the report. `stemforge rerender`
  reproduces every audio file bit for bit on all three songs, and an
  export from the app is byte-identical to one from the CLI.
- **Reopening:** after the project was remixed for Car, opening the
  export file offered the exported mix back. Accepted, it rendered the
  exported master's exact SHA-256.
- **No network:** the CLI's auto-mix, export (with both encodes) and
  re-render, run under `sandbox-exec` with all network access denied
  (even DNS fails), work, and give the same bytes as online.
- **None of the 24-bit stems of the real songs clipped.** The synthetic
  test's stems do go over full scale; there the export reports it, and
  float stems avoid it.
- **Tests:** `swift test` 20 tests in 6 suites; worker 26 tests. New:
  - SHA-256 in pieces against known vectors;
  - the dither the same in pieces, within 1 LSB and without bias;
  - an export on the synthetic project: twice identical, the YouTube
    refit at −14 LUFS and ≤ −1 dBTP, re-render identical, and the stems
    summing to the master's input to −120 dBFS.

## The brief's acceptance items

| Item | Where | Result |
|---|---|---|
| The null test (Phase 1) passes on 3+ real Suno tracks | PHASE1 | passes (bit-identical) |
| Preview vs offline render within −90 dBFS | PHASE4, `stemforge preview-null` | bit-identical on all three songs |
| The same input twice gives the same output hash | PHASE3 (mix), this phase (export, `rerender`) | identical |
| With no network, everything works once the models are present | this phase (sandboxed run); D15 for the start-up check, which you can turn off | works |
| `docs/DECISIONS.md` records each architecture choice and why | D1–D19 | done |

## Findings you should know about

1. **Encoders still push peaks up.** At −1 dBTP, YouTube's AAC brings
   peaks back to −0.2 to −0.6 dBTP on these songs, still under 0. The
   report gives the figures for each song.
2. **The YouTube file is a refit, not a re-master,** when your target is
   something else: the stems and the master's EQ and glue stay as they
   are, and only the drive and ceiling change. If you want YouTube to be
   the main target, auto-mix for YouTube.
3. **The report's figures depend on your ffmpeg.** The audio files are
   reproducible to the bit; the report is reproducible only with the
   same ffmpeg (its version is in the report).

## Not done

- **Linux:** the export and the CLI are shared code. All 20 tests,
  including the export tests, pass in the Linux container (Ubuntu 24.04,
  Swift 6.4). The GTK window has no desk or export sheet yet, and a run
  on real Linux hardware is still open.
- **Open with Stem Forge** from Finder (a registered document type) is
  not set up; File > Open Project opens the export file.
