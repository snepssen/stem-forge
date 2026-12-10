# Stem Forge

A local-first desktop app that takes a finished Suno song, splits it into
stems, works out how the stems fight each other, and mixes and masters it so
it translates to bad playback: car speakers, phone speakers, laptops,
Bluetooth boxes and YouTube's re-encode. Every decision comes from analysing
this track and its own stems. Nothing is matched to another song.

No telemetry, no analytics, no crash reporting, no app updater. The network
is used for two things only: a model download you choose, checked against
pinned checksums, and a check for a newer model list at start (one request
to an address you can see in Settings, and you can turn it off; see D15).

Website: <https://snepssen.github.io/stem-forge/>

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/snepssen/stem-forge/main/install.sh | sh    # macOS (Apple Silicon), Linux
```
```powershell
irm https://raw.githubusercontent.com/snepssen/stem-forge/main/install.ps1 | iex          # Windows, through WSL 2 (untested)
```

The installers take the latest release, check it against its SHA256SUMS, and
ask before building the worker's Python environment (PyTorch, from the hashed
lockfile) beside your models. They are separate from the app, which still
downloads nothing on its own (D21). Windows has no native build: install.ps1
puts the Linux build into WSL 2. It is untested; if it breaks, tell me on
[Telegram](https://t.me/snepssen), at snepssen@proton.me, or in an issue.

## Build

**Status: Phase 5 (export): every phase of the brief is built.** See
[docs/PHASE5.md](docs/PHASE5.md), [docs/PHASE4.md](docs/PHASE4.md), [docs/PHASE3.md](docs/PHASE3.md), [docs/PHASE2.md](docs/PHASE2.md) and [docs/PHASE1.md](docs/PHASE1.md) for results, [docs/PHASE0.md](docs/PHASE0.md)
for the stack spike, [docs/DECISIONS.md](docs/DECISIONS.md) for why things are
the way they are, and [MODELS.md](MODELS.md) (and the app's Components window) for the separation models and
their licences.

```bash
scripts/setup-worker.sh                      # the worker's pinned Python env (worker/.venv)
swift test                                   # core + pipeline tests, macOS or Linux
scripts/build-mac.sh [release --dist]        # build/Stem Forge.app (--dist: the release zip)
scripts/make-icons.sh                        # re-render the icon from packaging/icon/stem-forge.svg
scripts/linux/package.sh x86_64 [--test]     # build/stem-forge-<version>-linux-x86_64.tar.gz (docs/LINUX.md)
swift build -c release --product stemforge
.build/release/stemforge models              # what is installed, with licences
.build/release/stemforge import-models       # copy pinned models from a UVR5 install
.build/release/stemforge build song.wav      # mode A: separate, clean up, null test
.build/release/stemforge build "Song Stems" [--original song.wav]   # mode B: Suno stems
.build/release/stemforge analyze "Song (Stem Forge)" [--force]      # (re)write analysis.json
.build/release/stemforge profiles                                    # loudness targets (JSON)
.build/release/stemforge preview-null "Song (Stem Forge)"           # live preview against export
.build/release/stemforge export "Song (Stem Forge)" --stems --youtube   # master, stems, YouTube file, project file
.build/release/stemforge rerender "Song (Stem Forge export)/Song.stemforge.json"   # same bytes again?
.build/release/stemforge mix "Song (Stem Forge)" --profile youtube  # auto-mix → mix.json, with the reasons
.build/release/stemforge album "A (Stem Forge)" "B (Stem Forge)" --profile youtube
```

MIT licence. See [LICENSE](LICENSE).
