# Phase 2: the analysis engine (2026-12-09)

Every project now gets an `analysis.json`: what each stem does over time, how
the stems fight each other, where the song's sections are, and how the mix
will survive small speakers, mono and lossy encoding. Phase 3's auto-mix
decides from this file, and the app shows all of it in a new **Analysis**
view (toolbar: Stems | Analysis, or ⌘1 / ⌘2).

It runs at the end of every build and when a project is opened (a quick
check: nothing is redone unless the stems or the analysis code changed).
File → Analyse Again forces a fresh run. `stemforge analyze <project>` does
the same from the command line.

## What is measured

**Per stem, per 100 ms frame** (and for the mix, the sum of every stem
including the residual, which is the original to float32 precision):

- energy in seven bands: sub 20–60, bass 60–120, low-mid 120–400, mid
  400–2k, presence 2–6k, brilliance 6–12k, air 12k+ (plus 1–5 kHz for the
  vocal-against-instruments check);
- short-term loudness (BS.1770, 3 s window centred on the frame), crest
  factor (peak over RMS in the frame);
- stereo width (side over mid+side energy) and L/R correlation per band;
- whether the stem is playing.

**Per stem:** integrated loudness and loudness range (EBU R 128), sample and
true peak, onsets (spectral flux), a long-term spectrum (1/6 octave), and for
drums every kick hit with its "punch" (first 30 ms against the tail).

**Vocal pitch range:** YIN pitch tracking at 10 ms, sustained notes (≥ 150 ms
within ±0.35 semitone), and the lowest and highest note held for at least
0.5 s in total, so the vocal high-pass can sit just below the lowest. Two
guards: a note with no energy at its own fundamental is YIN's octave-too-low
mistake and is moved up an octave; a part voiced less than 15 % of the time
(choirs, chords, sparse backing) is marked unreliable and not used.

**Between stems:** a masking map. Per pair of stems, per band, per frame: a
collision is where the band is audible and both stems carry at least 10 % of
its energy. Each pair/band gets a share of the time, a strength (quieter over
louder, 1 = equally loud) and the exact stretches. The brief's checks come
first in the log: bass against kick (sub and bass bands, plus a per-kick
check of the bass's level in the kick band), bass against the low-mid of
Other, vocals against Other at 1–5 kHz.

**Sections:** bass and drums activity on a 2 s scale (fills and one-bar gaps
ignored), edges put back on the exact frame. Full while bass and drums both
play; Intro before the first Full, Outro after the last, Breakdown between.
Every stem coming in or dropping out, and every 6 dB rise or drop of the whole
mix, is an event.

**Translation, on the mix:**

- the share of the bass energy (20–120 Hz) that is sub-only (below 60 Hz),
  for the mix and per stem;
- mono-fold loss, overall and per band (0 dB loses nothing, −3 dB means
  unrelated channels);
- codec damage: the mix through AAC 128 kbit/s and Opus 160 kbit/s with the
  user's own ffmpeg (a separate program, never shipped), decoded, aligned and
  compared: change per band, codec noise per band, where the top end stops,
  pre-echo before hits, hit peaks, true peak and loudness after encoding.
  Without ffmpeg this part says "not measured" and everything else works.

## Results on "Snow & Cake"

| | O Come, Save Me (5:04, Suno stems) | Now or Later (3:38, Suno stems) |
|---|---|---|
| Analysis time (M1) | 42 s | 29 s |
| Mix | −15.9 LUFS, LRA 8.1 LU, −4.0 dBTP | −13.8 LUFS, LRA 7.1 LU, +0.2 dBTP |
| Sub share of the bass | 49 % (drums 67 %, bass stem 10 %) | 53 % |
| Mono fold | −0.4 dB (air −1.3 dB) | −0.3 dB (presence −0.6 dB) |
| Kicks; bass within 6 dB of the kick | 422; 12 % | 4 % |
| Vocal range | G2 (97 Hz) – A♯5 (938 Hz) | D3 (147 Hz) – G♯5 (827 Hz) |
| Sections | 9: Intro, then Full and Breakdown alternating, Outro | 8: Intro, Full/Breakdown alternating |
| Vocals × Other, 1–5 kHz | 15 % of the time | 52 % |
| AAC 128k | noise −20.2 dB below the music, top end to 17.8 kHz, pre-echo 1 % of hits | −18.8 dB |
| Opus 160k | −24.6 dB, full band | −23.1 dB |

- **Checked against an independent meter:** integrated loudness, loudness
  range and true peak agree with ffmpeg's `ebur128` filter on all seven tracks
  of "O Come, Save Me" to ffmpeg's 0.1 rounding. The worker's tests repeat this
  check (the ebur128 parsing follows media-preflight's).
- **Deterministic:** re-running the analysis gives a byte-identical file
  (SHA-256 compared on "Now or Later").
- **Full pipeline:** `stemforge build` on "Now or Later Stems" ran ingest,
  cleanup, the null test (bit-identical) and the analysis in 64 s.
- **Tests:** 25 worker tests on synthetic material with known answers
  (EBU reference tone, true peak between samples, kick and onset timing,
  pitch range and the octave guard, sections, masking, mono fold, pre-echo on
  clicks after silence, caching and determinism, the ffmpeg cross-check) and
  the 6 Swift tests, whose pipeline test now runs the analysis too.

![The Analysis view: sections, short-term loudness with bass and drums entries, translation](img/analysis-song.jpg)

![The masking map: share of the time each pair of stems collides per band; a click shows when](img/analysis-masking.jpg)

## Findings you should know about

1. **On these songs the sub comes from the drums, not the bass.** In
   "O Come, Save Me" 67 % of the drums' low end is below 60 Hz (Suno's kick
   carries an 808-style sub), against 10 % for the bass stem. Phase 3's
   "psychoacoustic bass" therefore has to look at the kick too, not only the
   bass stem.
2. **Pre-echo is rare on full mixes at these bitrates.** The measure does see
   it (on clicks after silence AAC 128k smears 55 % of hits, Opus 160k 90 %),
   but in a dense mix the music around each hit hides it. The codec numbers
   that move are codec noise in presence/brilliance/air and AAC's top end at
   about 17.8 kHz, which is where Phase 3's "put clarity in 2–8 kHz, not in
   the air" rule will be checked.
3. **The lead-vocal stems span three octaves.** "O Come, Save Me" holds G2–A2
   in one phrase (about 2:54–3:02) and G♯5–A♯5 at 3:29 and 4:12–4:29. Both are
   consistent runs, not stray frames, so they are reported as they are; give
   them a listen if a three-octave range sounds wrong for the singer.
4. **Suno's stems don't null against the master**, as found in Phase 1, so
   the analysis is of the stems' sum. When the master is given, the residual
   carries the difference and is part of the mix the analysis measures.

## What Phase 2 did **not** do

- **No decisions.** The analysis only measures; Phase 3 turns it into the
  mix, each rule writing its line to the log.
- **The Phase 1 cleanup thresholds are unchanged.** The analysis now gives
  the per-band data to tune them with, but none of the test songs gave a
  reason to.
- **Linux:** the worker side (the analysis itself and `stemforge analyze`) is
  shared and pure numpy/scipy; the GTK window has no analysis view yet.

## Reproduce

```bash
worker/.venv/bin/python -E -s -m unittest discover -s worker/tests
swift test
.build/debug/stemforge build "Now or Later Stems" --projects /tmp/sf     # build + analysis
.build/debug/stemforge analyze "/tmp/sf/Now or Later (Stem Forge)" [--force] [--no-ffmpeg]
```
