# Blind mastering comparison

Open `index.html` in the generated audition folder. Play a passage and switch between A, B and C without moving the playhead. The player loops the same passage for all three versions. Choose a preference or “No preference,” and optionally rate whether your pick kept the song’s character. Revealing the mixes locks the session’s responses. The player saves responses locally when the browser supports storage for local files, and you can download them as JSON.

Each song supplies a dense, vocal or sparse, and rhythmic passage when the analysis has enough distinct material. Try Flat on your actual playback setup, or pick Phone Speaker, Laptop, or Car Cabin to hear Stem Forge’s existing approximations. Levels are matched separately in each simulation, so compare letters with the playback setting held fixed.

## Rebuild a pack

```sh
swift build -c release --product stemforge
.build/release/stemforge audition "First Song (Stem Forge)" "Second Song (Stem Forge)" \
  --out build/my-audition --profile youtube --seed 20261211
```

Use built and analysed projects with the actual exported mix as their reference. For exported Suno stems, create a project with `stemforge build <stems-folder> --original <exported-master.wav> --projects <output-folder>`. Build the audition into a new output directory. FFmpeg is optional. For a repeat of the codec-aware Auto-Mix, use the same FFmpeg build, project files, Stem Forge build and delivery profile.

The seed assigns letters in a shuffled cycle of the six possible orders. Hold the seed and input order fixed to reproduce assignments, or change the seed for a fresh blind session. Keep the whole pack folder together. The player reads the audio from that folder and works offline.

## Master EQ retest

```sh
.build/release/stemforge audition "Now or Later (Stem Forge)" \
  --master-eq-retest build/snow-and-cake-blind \
  --out build/now-or-later-eq-retest --seed 2026121102
```

The retest reuses the saved Auto-Mix settings, delivery profile and three Flat and Phone passages from the source pack. It verifies the master and stem hashes against that pack. The middle processing option applies only the saved Auto-Mix master EQ to the original, followed by constant gain for delivery headroom. There is no new Auto-Mix or codec pass.

Rate clarity and song character for each letter, or mark “No audible difference” independently for either quality. The download contains the two ratings for each trial, its blind status, and the pack identifier. It is named `stem-forge-eq-retest-responses.json`.

## Section-aware handoff

```sh
.build/release/stemforge audition "It Smells Like Christmas (Stem Forge)" \
  --section-aware build/snow-and-cake-blind \
  --out build/snow-and-cake-section-aware --seed 2026121103
```

This experiment looks for an audible lead vocal that falls away as a melodic stem enters. It checks the individually exported instruments to identify the part taking over. For each side of the handoff, the prototype lifts the foreground when supported by the stem and residual, and can dip an overlapping band in a competing stem. Changes fade in and out on the original master. The render measures the original loudness on each side and compensates with gain.

The test reuses the saved Current Auto-Mix from the source pack. For Flat and Phone playback, it matches all three audition versions to the original passage’s measured level within that playback setup. The pack fails if a version cannot reach that level within the true-peak ceiling. Rate clarity and character separately, and download the responses as `stem-forge-section-aware-responses.json`. The audition does not write changes to the song or project.

For the follow-up, use `--section-aware-stronger build/snow-and-cake-section-aware` with a fresh output folder and seed. It gives the featured parts more level and brings out the incoming instrument’s articulation, with no overlapping drum EQ cut after the handoff. The original, saved Auto-Mix, and stronger candidate are matched to the same original passage loudness. Its responses download as `stem-forge-handoff-round-two-responses.json`.

For the EQ-only comparison, use `--stem-eq-only build/snow-and-cake-handoff-round-two` with a fresh output folder and seed. It verifies the passage against the source pack, keeps the stem faders fixed, and uses EQ to bring out the keyboard body and make room around the lead vocal. A single audition gain per version and playback setup matches the original passage’s loudness. The player exports `stem-forge-stem-eq-responses.json`.

## Comparison methods

- **Current Auto-Mix** runs the production path for the chosen profile. It uses FFmpeg when available and leaves the saved project mix alone.
- **Residual-aware candidate** applies a bounded blend of the processed stems against the source master. Residual energy and cancellation with the stem sum reduce that blend. It omits added stem transient shaping and compression, caps keyed cuts at 1 dB, and uses a small amount of the automatic master EQ. It backs off both the stem blend and EQ if loudness range or peak-to-loudness falls by more than 0.5 LU or dB, with the original as its fallback. Delivery fitting uses constant gain.
- **Delivery-safe original** uses the actual exported master with constant gain up to the profile’s loudness target and PCM true-peak ceiling. A peak-constrained original may land quieter than the target. Codec overshoot is outside that PCM guarantee.

The renderer starts each master at frame zero. It applies the monitor simulation before measuring and matching each passage. It uses identical short loop fades and only attenuates to reach the common audition level. Every written 24-bit A/B/C set is remeasured and must be within 0.10 LU across all versions. The audit records full-song and trial measurements, settings, and audio hashes. Open `audit.json` after listening if you want to inspect the method assignments.

## Tone wand and saved preset

```sh
.build/release/stemforge audition "First Song (Stem Forge)" "Second Song (Stem Forge)" \
  --tone-preset "My saved preset" --out build/my-tone-test --seed 2026121110
```

Give the preset's local name, its JSON file, or an export manifest made with **Apply to Master**. The first wand suggestion for each song uses the local preference history at build time. The audit captures the resulting filter settings. The wand and the saved preset both shape the supplied Suno master directly. A gain-only original is the third version.

One passage per song is heard in Flat and Phone playback. The song order rotates through dense, vocal, and rhythmic passages. Each playback setup gets its own loudness match. Rate clarity and character independently or mark “No audible difference” for either. The response file is `stem-forge-tone-wand-responses.json`.

### Half-strength Tone follow-up

```sh
.build/release/stemforge audition "Calm Before the Boom (Stem Forge)" "Now or Later (Stem Forge)" \
  --tone-weaker-retest build/snow-and-cake-tone-blind \
  --out build/snow-and-cake-tone-followup --seed 2026121111
```

The first project supplies both recorded curves at half their original Strength and gets a non-overlapping passage. Any other projects use those same curves and keep their passages from the source pack. The player downloads `stem-forge-tone-followup-responses.json`.
