# Phase 3: the auto-mix (2026-12-10)

One button. Stem Forge reads the song's analysis, decides stem by stem what
helps it on phones, laptops, car speakers and lossy encodes, writes every
decision as a plain sentence, and masters to a loudness profile. Nothing is
matched to another song.

- **In the app:** the toolbar's **Auto-Mix** button (its menu picks the
  target), File → Auto-Mix (⇧⌘M) or Auto-Mix Album…, and a new **Mix** tab
  (⌘3). The tab shows the target and why it was chosen, a Processed /
  Original switch at matched loudness, before and after, and every decision
  grouped by stem.
- **CLI:** `stemforge mix <project> --profile youtube [--render out.wav]`,
  `stemforge album <project>… --profile youtube`, `stemforge profiles`.
- **Saved as** `mix.json` in the project: the settings of every processor,
  the profile, the decisions, the before and after loudness, and the codec
  check.

## What the rules do

| Brief | Rule (and what it reads) |
|---|---|
| Harmonics on the bass, scaled by the sub-only ratio | 2nd/3rd harmonics of everything below 120 Hz, amount from the stem's share below 120 Hz and the sub's part of it. On the drums too (below 100 Hz): on Suno stems the sub is mostly in the kick (Phase 2 finding) |
| Bass mono below ~120 Hz, high-pass 25–30 Hz | Bass (and drums) high-pass at 28 Hz; mono below 120 Hz on the bass, and on any stem that is wide down there |
| Duck the bass on each kick | When the bass is within 6 dB of the kick on ≥ 5 % of kicks: 2–5 dB, 1 ms in, release from the kick spacing, keyed by the drums' 35–150 Hz |
| Frequency-selective ducking when the bass comes in | Dips around 180 Hz in Other and Vocals, keyed by the bass, where the masking map shows them colliding in 120–400 Hz |
| Transients on drums, scaled by crest factor | Transient shaper, amount `(15 − crest)/8` |
| Vocal high-pass below the lowest fundamental | 0.7 × the lowest sustained note (half an octave below; the log states the loss on that note) |
| Dip in Other at 1–5 kHz keyed by the vocal, where they collide | Yes, depth from the masking share and strength |
| De-ess before any presence lift | De-esser at 6.5 kHz on the loudest sibilance; any presence lift comes after it |
| Clarity in 2–8 kHz, not air | Master tilt: a 3.5 kHz bell and a 200 Hz shelf from the measured slope. Air is never boosted; a −1 dB shelf above 12 kHz where AAC's noise is close to the music there |
| Check each change against the codec | The treble and attack moves are halved, then dropped, if AAC/Opus (or MP3) noise or pre-echo gets worse |
| Glue → tilt → true-peak limiter | Glue at about 1 dB average reduction; lookahead limiter with 4× oversampled peak detection, written in the core |
| Profiles as JSON | YouTube, Streaming, Car / Loud, **MP3 320 kbit/s**, **Audiophile**, Custom; your own files add to them |
| Album mode | One loudness and one spectral slope (the album's mean) for every track |

## Results

All on the M1, from the Suno stems of "Snow & Cake".

| Song, profile | Before | After | Notes |
|---|---|---|---|
| O Come, Save Me, YouTube | −15.9 LUFS, −4.0 dBTP, LRA 8.1 | −14.0 LUFS, −1.0 dBTP, LRA 7.2 | limiter acts on 4 % of the song, at most 2.3 dB |
| O Come, Save Me, Car / Loud | | −9.0 LUFS, −1.0 dBTP, LRA 3.7 | up to 11 dB of limiting, said in the log |
| O Come, Save Me, MP3 320 | | −12.0 LUFS, −1.0 dBTP | after the MP3 encode, peaks at −0.74 dBTP |
| O Come, Save Me, Audiophile | | −18.0 LUFS, −2.5 dBTP | the limiter never acts |
| Album of three, YouTube | slopes −4.4, −2.8, −4.8 dB/oct | all −14.0 LUFS, −1.0 dBTP; tilt toward −4.0 | 292 s for three songs |

- **Checked independently:** the worker's meter reads the rendered master
  at −14.03 LUFS and −0.99 dBTP.
- **Deterministic:** two runs give byte-identical `mix.json` and renders.
- **Still a null:** the Phase 1 bypass null test passes bit-identical
  through the new engine on "Now or Later" and "Cattle on the Loose".
- **Speed:** one auto-mix takes 60–130 s. The full processing chain renders
  at 33× real time on one core, so live playback uses about 3 % of a core.
- **Tests:**
  - Swift: every processor on, rendered in blocks of 1 to 8192 frames,
    identical; an idle limiter is bit-transparent and aligned; the
    ceiling holds between samples; the meter reads the EBU reference tone
    at three sample rates; the auto-mix on the synthetic project, for
    YouTube and Car, run twice.
  - Worker: 26 tests, including `measure_audio`.

![The Mix tab: target and why, matched A/B, before/after, every decision by stem](img/mix-view.jpg)

## Findings you should know about

1. **Encoders push peaks over the ceiling.** At −1 dBTP, AAC 128k brings
   peaks back to about +0.05 to +0.3 dBTP; Opus 160k stays just under 0, and
   MP3 320 at −0.74. The brief's −1 dBTP for YouTube is kept, and the log
   states the post-encode peak. A Custom profile at −2 dBTP avoids it, if
   that matters to you.
2. **Car / Loud costs dynamics:** to reach −9 LUFS, "O Come, Save Me" needs
   up to 11 dB of limiting, and its loudness range falls from 8.1 to 3.7 LU.
   The log says so. On a sparse song the limiter can't reach −9 at all;
   Stem Forge then stops where the song tops out, instead of clipping.
3. **The treble moves survive the codecs:** on all three songs, the codec
   check found the encoded mix no worse with them (within 0.4 dB), so
   nothing was backed off. The check itself is tested: it backs off when
   noise rises.
4. **The thresholds are first choices** from three songs (listed in D17).
   This is the place where your ears matter most: the harmonics amount, the
   kick duck depth and the transient lift are the ones to judge first.

## What Phase 3 did **not** do

- **No manual tuning yet.** The settings are in `mix.json`; Phase 4's panels
  edit them, and its log will jump to the control a line changed (each
  decision already names its control).
- **No export yet** (Phase 5). `stemforge mix --render` writes a listening
  copy for now.
- **Linux:** the rules, processors and CLI are shared; the GTK window has no
  Mix tab yet.
