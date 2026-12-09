#!/usr/bin/env python3
# Stem Forge — MIT licence.
# Measures every installed separation model on the same material, so the
# component manager can say which is faster and which separates better
# without mixing figures from different papers and test sets.
#
# Material: Suno stem folders. The stems are summed into a mix (so the truth
# is known exactly), an excerpt is separated, and each model's output is
# scored against the stems it should recover:
#   pass 1 (vocals models): vocals vs Lead + Backing Vocals
#   pass 2 (instrument models): drums, bass and other on the true instrumental
# Score: SDR = 10·log10(Σ ref² / Σ (ref − est)²), in dB, higher is better.
# Speed: seconds of audio per second of processing, after an untimed warm-up
# run (model loading and GPU kernel compilation excluded).
#
# Usage: worker/.venv/bin/python scripts/bench-models.py <stems folder>... \
#        [--seconds 30] [--offset 60] [--device auto] [--models dir]
# Writes worker/stemforge_worker/benchmarks.json (the app reads it).
import argparse
import json
import platform
import re
import subprocess
import sys
import time
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "worker"))
from stemforge_worker import pipeline, registry, separators, wavio  # noqa: E402

VOCAL = re.compile(r"vocal|choir|harmon|bgv", re.I)
DRUMS = re.compile(r"drum|percussion|snare|kick|hat|cymbal", re.I)
BASS = re.compile(r"\bbass\b", re.I)


def sdr(ref, est):
    ref = ref.astype(np.float64)
    err = ref - est.astype(np.float64)
    return float(10 * np.log10((np.sum(ref ** 2) + 1e-12) / (np.sum(err ** 2) + 1e-12)))


def load_song(folder, seconds, offset):
    parts = {"vocals": None, "drums": None, "bass": None, "other": None}
    rate = None
    for f in sorted(Path(folder).glob("*.wav")):
        a, r = wavio.read_stereo(f)
        rate = rate or r
        if r != rate:
            raise SystemExit(f"{f}: rate {r} differs from {rate}")
        start = int(offset * r)
        a = a[:, start:start + int(seconds * r)].astype(np.float64)
        name = re.sub(r"^\s*\d+\s+", "", f.stem)
        g = "vocals" if VOCAL.search(name) else "drums" if DRUMS.search(name) else "bass" if BASS.search(name) else "other"
        parts[g] = a if parts[g] is None else parts[g] + a
    n = max(p.shape[1] for p in parts.values() if p is not None)
    for g, p in parts.items():
        parts[g] = np.zeros((2, n)) if p is None else p
    # Everything at the models' rate, in float32 as the app feeds them.
    parts = {g: pipeline.resample(p, rate, pipeline.MODEL_RATE).astype(np.float64) for g, p in parts.items()}
    return parts


def machine():
    try:
        chip = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip()
    except OSError:
        chip = ""
    return chip or f"{platform.system()} {platform.machine()}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("folders", nargs="+")
    ap.add_argument("--seconds", type=float, default=30)
    ap.add_argument("--offset", type=float, default=60)
    ap.add_argument("--device", default="auto")
    ap.add_argument("--models", default=str(Path.home() / "Library/Application Support/Stem Forge/models"))
    ap.add_argument("--only", nargs="*")
    args = ap.parse_args()

    device = separators.pick_device(args.device)
    songs = {Path(f).name.removesuffix(" Stems"): load_song(f, args.seconds, args.offset) for f in args.folders}
    out_path = ROOT / "worker/stemforge_worker/benchmarks.json"
    old = json.loads(out_path.read_text()) if out_path.is_file() else {}
    results = old.get("models", {})

    for m in registry.load_registry():
        if args.only and m["id"] not in args.only:
            continue
        if not registry.status(args.models, m)["installed"]:
            print(f"skip {m['id']}: not installed")
            continue
        separators._set_deterministic(device)
        # The app's settings: spectrogram models with overlap 2 (SeparationSettings.vocalsOverlap).
        sep = separators.build(args.models, m, device, 2 if m["pass"] == "vocals" else None)
        # Untimed warm-up: the first call on the GPU compiles its kernels.
        first = next(iter(songs.values()))
        sep((first["drums"] + first["bass"] + first["other"])[:, :pipeline.MODEL_RATE * 10].astype(np.float32))
        audio_s = proc_s = 0.0
        scores = {}
        for song, p in songs.items():
            if m["pass"] == "vocals":
                mix = p["vocals"] + p["drums"] + p["bass"] + p["other"]
                t = time.time()
                est = sep(mix.astype(np.float32))
                proc_s += time.time() - t
                scores.setdefault("vocals", []).append(sdr(p["vocals"], est["vocals"]))
                scores.setdefault("instrumental", []).append(sdr(mix - p["vocals"], mix - est["vocals"]))
            else:
                inst = p["drums"] + p["bass"] + p["other"]
                t = time.time()
                est = sep(inst.astype(np.float32))
                proc_s += time.time() - t
                other = sum(a for k, a in est.items() if k not in ("drums", "bass"))
                for g, e in (("drums", est["drums"]), ("bass", est["bass"]), ("other", other)):
                    scores.setdefault(g, []).append(sdr(p[g], e))
            audio_s += p["vocals"].shape[1] / pipeline.MODEL_RATE
            print(f"{m['id']:28s} {song:28s} " + " ".join(f"{k} {v[-1]:5.2f}" for k, v in scores.items()), flush=True)
        del sep
        results[m["id"]] = {
            "speed_x_realtime": round(audio_s / proc_s, 2),
            "sdr_db": {k: round(float(np.mean(v)), 2) for k, v in scores.items()},
            "device": device.type,
            "overlap": 2 if m["pass"] == "vocals" else 0.25,
        }
        print(f"{m['id']:28s} speed {audio_s / proc_s:.2f}× real time", flush=True)

    out = {
        "note": "Written by scripts/bench-models.py. SDR in dB against Suno's own stems (higher is better); "
                "speed in seconds of audio per second of processing (higher is faster), model loading and warm-up excluded.",
        "machine": machine(),
        "material": f"{len(songs)} Suno songs ({', '.join(songs)}), {args.seconds:.0f} s each from {args.offset:.0f} s, "
                    "stems summed into the mix",
        "models": results,
    }
    out_path.write_text(json.dumps(out, indent=2, sort_keys=True) + "\n")
    print(f"wrote {out_path}")


if __name__ == "__main__":
    main()
