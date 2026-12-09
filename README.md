# Stem Forge

A local-first desktop app that takes a finished Suno song, splits it into
stems, works out how the stems fight each other, and mixes and masters it so
it translates to bad playback: car speakers, phone speakers, laptops,
Bluetooth boxes and YouTube's re-encode. Every decision comes from analysing
this track and its own stems. Nothing is matched to another song.

No telemetry, no analytics, no crash reporting, no updater, no network, except
one explicit, user-initiated model download with checksums.

**Status: Phase 0 (stack spike).** See [docs/PHASE0.md](docs/PHASE0.md) for the
measurements and [docs/DECISIONS.md](docs/DECISIONS.md) for why the stack is what it is.

```bash
swift test                                   # core tests, macOS or Linux
scripts/build-mac.sh                         # build/Stem Forge.app
swift build -c release --product sf-spike
.build/release/sf-spike gen /tmp/stems       # six synthetic stems
.build/release/sf-spike run /tmp/stems /tmp/out   # live + offline + null test + worker
```

MIT licence. See [LICENSE](LICENSE).
