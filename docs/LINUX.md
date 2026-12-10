# Linux parity (2026-12-10)

The GTK 4 / libadwaita window now does what the Mac app does: Stems,
Analysis and the Mix desk, Components and Settings, Auto-Mix (one song or an
album), export, and re-render. It runs on the Steam Deck from a tarball,
through GNOME's Flatpak runtime because SteamOS has no libadwaita.

```bash
scripts/linux/package.sh x86_64      # build/stem-forge-0.1.0-linux-x86_64.tar.gz (44 MB)
```

In the tarball:

```bash
scripts/setup-worker.sh              # once: the worker's Python environment (needs uv or Python 3.12)
./stem-forge                         # the window
./install-desktop.sh                 # add it to the app list
./stem-forge cli rerender "Song (Stem Forge export)/Song.stemforge.json"
```

![The Mix desk on the Steam Deck, playing the codec preview](img/deck-mix.jpg)

![The Analysis page on the Steam Deck](img/deck-analysis.jpg)

![The Stems page on the Steam Deck](img/deck-stems.jpg)

## Tested on the Steam Deck (SteamOS 3.11, x86_64)

| | Result |
|---|---|
| Window | Opens through the launcher's Flatpak path (GNOME runtime 50); Wayland and XWayland both work. |
| Live audio | Plays through PipeWire's PulseAudio socket, keeps real time; the app uses 45 % of one core while playing (8 threads available). |
| Codec preview | The host's own ffmpeg (9.0.2) runs from inside the runtime through `flatpak-spawn`; AAC 128k at 133 kbit/s, peaks −0.6 dBTP, as in the container. |
| Model-list check | Works from inside the runtime. |
| File chooser | KDE's, through the desktop portal. |
| CPU separation | 30 s excerpt, default models: pass 1 169 s, pass 2 16 s, 3 min 20 s with the analysis. Null test −174.6 dBFS. A full song takes about 20 min. |
| Re-render | The export from Linux aarch64 re-renders bit-identically on the Deck. |

## The same bytes on every platform?

| Master.wav from the same project file | |
|---|---|
| Linux aarch64 vs Linux x86_64 (Steam Deck) | **identical** |
| Linux vs macOS | **one sample in 20.9 million differs, by 1 LSB** (−138 dBFS) |

Each platform repeats itself exactly. Between Linux and macOS, Apple's maths
library most likely rounds one function call differently in the last bit. Making them match
exactly would mean the core's own `exp`/`log`/`pow`; see D20. Separation
differs by −129 dB between CPU architectures (float32 kernels), which is
why the separation cache is per machine.

## What changed

- `scripts/linux/package.sh` and `Dockerfile.build`: the release build
  (Swift runtime static, GTK and libadwaita from the system or the runtime,
  never bundled).
- `packaging/linux/`: the launcher, the desktop entry and its installer,
  and the tarball's README.
- Inside Flatpak, the ffmpeg search ignores the runtime's own copy and uses
  the host's through a shim.
- `setup-worker.sh` asks for uv or Python 3.12 rather than trying another
  Python.

## Not done

- **Releases:** no CI workflow builds the tarball yet, and nothing is
  published. The site still says "build from source".
- **An icon:** the desktop entry uses the theme's generic audio icon.
- **Game Mode:** only tested in Desktop Mode. In Game Mode the window
  would need to be added to Steam as a non-Steam game.
- **Linux Mint:** the launcher's other path (system GTK 4 and libadwaita,
  no Flatpak) is tested only in the Ubuntu 24.04 container, not on a desktop.
