# Phase 4: the preview and tuning desk (2026-12-10)

The Mix tab is now a desk. You can hear the mix as it will be exported
next to the original and a codec round-trip, at matched loudness. You can
listen through a simulated phone, car or earbuds, and change every setting
the auto-mix made while meters and a live spectrum show what it does.

```bash
scripts/build-mac.sh                    # build/Stem Forge.app → a project → Mix
.build/release/stemforge preview-null "Song (Stem Forge)"   # live path against export
```

![The desk with Vocals selected: mixer, decision log, EQ over the live spectrum](img/desk-vocals.jpg)

## What is on the desk

- **Transport and A/B:** play/stop (space), and **Processed / Original /
  Codec**, switched without a gap (a 15 ms crossfade), always matched in
  loudness. The caption says by how much the louder one was turned down.
  ⌥⌘1/2/3 choose a version, and ⌥⌘B switches back and forth.
- **Codec preview:** AAC 128k, Opus 160k or MP3 320k through your own
  ffmpeg, decoded and lined up sample for sample, with its bitrate and
  post-encode peak. After an edit it is marked out of date until you press
  Encode Again.
- **Playback simulation:** Flat, Car Cabin, Phone Speaker, Laptop,
  Bluetooth Box, Earbuds. You only hear them; they are never exported.
- **Waveform** with the analysis's sections; click to seek.
- **Mixer:** a fader, pan, mute, solo and post-fader peak meter per stem;
  the Master row shows drive, short-term loudness and limiting.
- **Inspector**, for the selected stem:
  - level and mono-below;
  - parametric EQ (up to 6 bands, dots to drag) over the live spectrum,
    with the stem as it came as a ghost;
  - sidechain and dynamic EQ (keyed by itself or another stem);
  - saturation;
  - transients;
  - compressor.

  For the master:
  - the loudness target, with "hold the loudness at the target";
  - meters: momentary, short-term and integrated LUFS, true peak and its
    max, correlation, glue and limiter reduction;
  - EQ, glue compressor, drive and limiter.
- **Presets** on every stem and the master. Built in: Car, Small Speaker,
  YouTube, Hi-Fi, Club. You can save your own, as JSON.
- **The decision log:** clicking a line selects its stem, scrolls to the
  control it set and flashes it. Lines whose control you changed carry a
  pencil.
- **Undo/redo** for every change. Changes save to `mix.json` and are
  re-measured in the background; the before/after figures update.

![The master: target, before/after, live meters, EQ](img/desk-master.jpg)

## Results

- **Preview against export (the brief's acceptance item):** bit-identical,
  residual −∞ dBFS (the limit is −90). This was checked on all three Suno
  songs with the live path in odd block sizes (256, 512, 441, 1024, 13),
  the Phone Speaker simulation on and a −2 dB matched gain:

  | Song | Frames | Result |
  |---|---|---|
  | O Come, Save Me (Audiophile mix) | 14 572 800 | bit-identical |
  | Now or Later (YouTube) | 10 456 320 | bit-identical |
  | Cattle on the Loose (YouTube) | 12 478 080 | bit-identical |

- **Meters:** the live meters agree with the offline measurement (a test).
  In the app, on the YouTube mix, the live max true peak reads −1.0 dBTP,
  which is the ceiling.
- **Codec preview:** AAC 128k of "O Come, Save Me" took a few seconds and
  came back at 131 kbit/s, peaking at −2.7 dBTP on the Audiophile master.
  The decoder delay trimmed to 0 samples for all three codecs.
- **Determinism:** unchanged. The listening section never reaches a file,
  and all renders go through the export path.
- **Tests:** `swift test` 18 tests in 5 suites; worker 26 tests. New:
  - the preview nulls against export;
  - Original is the raw stem sum;
  - the live meters agree with the measurement;
  - FastRender agrees with a one-pass render;
  - holding the target reaches it;
  - the built-in presets load;
  - the spectrum reads a sine at 0 dB;
  - the simulations are monitoring only.

## Findings you should know about

1. **The simulations are approximations**, not measured devices. They are
   useful for judging the balance (does the bass survive a phone, is the
   vocal still on top in earbuds), not for fine EQ.
2. **The numbers while you tune are previews.** FastRender renders the song
   in parallel chunks with 3 s of preroll, so very slow envelopes could
   differ slightly at chunk boundaries. Export (Phase 5) will render in one
   pass and measure again.
3. **Holding the target fights large changes.** With "hold the loudness"
   on, turning a stem up turns the drive down, so the master stays at the
   target. That is deliberate (louder isn't better), but turn it off if you
   want to set the drive by hand.

## What Phase 4 did **not** do

- **No export yet** (Phase 5: master WAV 24-bit, stems, project file, a
  YouTube-ready file with its report).
- **Linux:** the core, presets, simulations and CLI (`preview-null`) are
  shared, but the GTK window has no desk yet.
- **No per-stem codec preview:** the codec round-trip is of the master
  only, which is what gets uploaded.
