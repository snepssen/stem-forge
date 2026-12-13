# Stem Forge worker — MIT licence.
#
# Phase 1: input → stems.
#   Mode A: one stereo mix → pass 1 (vocals/instrumental) → pass 2 (htdemucs on
#           the instrumental) → raw stems at the original rate, cached.
#   Mode B: a folder of Suno stems (up to 12) → raw stems as they are.
# Both then go through cleanup.clean(), which writes the project's stems.
import json
import os
import re
import time
from fractions import Fraction
from pathlib import Path

import numpy as np

from . import registry, wavio

PIPELINE_VERSION = "sep-1"  # bump when anything that changes separated audio changes
MODEL_RATE = 44100


def resample(audio, src, dst):
    if src == dst:
        return np.ascontiguousarray(audio, dtype=np.float32)
    from scipy.signal import resample_poly
    r = Fraction(dst, src)
    y = resample_poly(np.asarray(audio, dtype=np.float64), r.numerator, r.denominator, axis=-1)
    return y.astype(np.float32)


def fit_length(audio, n):
    if audio.shape[-1] >= n:
        return np.ascontiguousarray(audio[..., :n])
    return np.pad(audio, ((0, 0), (0, n - audio.shape[-1])))


def _cache_key(audio_sha, rate, models, device, overlaps):
    import hashlib
    blob = json.dumps({
        "pipeline": PIPELINE_VERSION, "audio": audio_sha, "rate": rate, "device": device,
        "models": [{"id": m["id"], "files": [f["sha256"] for f in m["files"]]} for m in models],
        "overlaps": overlaps,
    }, sort_keys=True)
    return hashlib.sha256(blob.encode()).hexdigest()[:24]


def separate(params, progress, log):
    """Mode A. params: input, project_dir, models_dir, vocals_model?, instruments_model?,
    device? ("auto"|"cpu"|"mps"), vocals_overlap?, instruments_overlap?"""
    import torch
    from . import separators

    src = Path(params["input"])
    project = Path(params["project_dir"])
    models_dir = params["models_dir"]
    vm = registry.model_by_id(params.get("vocals_model") or registry.default_model("vocals", models_dir)["id"], models_dir)
    im = registry.model_by_id(params.get("instruments_model") or registry.default_model("instruments", models_dir)["id"], models_dir)
    device = separators.pick_device(params.get("device", "auto"))
    overlaps = {"vocals": params.get("vocals_overlap"), "instruments": params.get("instruments_overlap")}

    mix, rate = wavio.read_stereo(src)
    audio_sha = wavio.sha256_audio(mix, rate)
    key = _cache_key(audio_sha, rate, [vm, im], device.type, overlaps)
    cache = project / "cache" / "separation" / key
    manifest_path = cache / "manifest.json"
    if manifest_path.is_file():
        manifest = json.loads(manifest_path.read_text())
        if all((cache / s["file"]).is_file() and wavio.sha256_file(cache / s["file"]) == s["sha256"]
               for s in manifest["stems"]):
            log(f"Separation cache hit ({key}): skipped both passes.")
            progress(1.0)
            manifest["cache"] = "hit"
            manifest["cache_dir"] = str(cache)
            return manifest
        log("Separation cache present but damaged; separating again.")

    cache.mkdir(parents=True, exist_ok=True)
    separators._set_deterministic(device)
    t0 = time.time()
    log(f"Pass 1: {vm['name']} on {device.type} ({mix.shape[1] / rate:.0f} s at {rate} Hz).")
    mix44 = resample(mix, rate, MODEL_RATE)
    sep1 = separators.build(models_dir, vm, device, overlaps["vocals"])
    vocals44 = sep1(mix44, lambda f: progress(0.05 + 0.55 * f))["vocals"]
    del sep1
    instrumental44 = (mix44.astype(np.float64) - vocals44).astype(np.float32)
    t1 = time.time()
    log(f"Pass 1 took {t1 - t0:.0f} s.")

    log(f"Pass 2: {im['name']} on the instrumental.")
    sep2 = separators.build(models_dir, im, device, overlaps["instruments"])
    parts44 = sep2(instrumental44, lambda f: progress(0.6 + 0.35 * f))
    del sep2
    log(f"Pass 2 took {time.time() - t1:.0f} s.")
    if device.type == "mps":
        torch.mps.empty_cache()

    n = mix.shape[1]
    stems = {"vocals": fit_length(resample(vocals44, MODEL_RATE, rate), n)}
    for name, a in parts44.items():
        # htdemucs's own "vocals" on the instrumental is what pass 1 left behind:
        # harmonies, doubles or bleed. Cleanup decides where it belongs.
        stems["instrumental_vocals" if name == "vocals" else name] = fit_length(resample(a, MODEL_RATE, rate), n)

    out = []
    for name, a in stems.items():
        f = cache / f"{name}.wav"
        wavio.write_float(f, a, rate)
        out.append({"name": name, "file": f.name, "sha256": wavio.sha256_file(f)})
    manifest = {
        "mode": "separate", "pipeline": PIPELINE_VERSION, "key": key, "rate": rate, "frames": n,
        "input": str(src), "input_audio_sha256": audio_sha, "device": device.type,
        "models": {"vocals": vm["id"], "instruments": im["id"]}, "overlaps": overlaps,
        "seconds": round(time.time() - t0, 1), "stems": out,
    }
    manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True))
    progress(1.0)
    manifest["cache"] = "miss"
    manifest["cache_dir"] = str(cache)
    return manifest


_SUNO_NAME = re.compile(r"^\s*\d+\s+")


def ingest(params, progress, log):
    """Mode B. params: stems_dir, project_dir, original? (the full mix, optional)."""
    folder = Path(params["stems_dir"])
    original = params.get("original")
    files = sorted(p for p in folder.iterdir() if p.suffix.lower() == ".wav" and not p.name.startswith(".") and p.is_file())
    if original:
        files = [p for p in files if not p.samefile(original)]
    if not files:
        raise ValueError(f"no WAV files in {folder}")
    if len(files) > 12:
        log(f"{len(files)} stems found; Suno exports at most 12, using all of them anyway.")
    stems, rate, n = {}, None, 0
    for i, f in enumerate(files):
        a, r = wavio.read_stereo(f)
        if rate is None:
            rate = r
        if r != rate:
            raise ValueError(f"{f.name} is {r} Hz, the other stems are {rate} Hz")
        name = _SUNO_NAME.sub("", f.stem)
        stems[name] = a
        n = max(n, a.shape[1])
        progress(0.8 * (i + 1) / len(files))
    alignment = None
    if original:
        mix, r = wavio.read_stereo(original)
        if r != rate:
            raise ValueError(f"the original is {r} Hz, the stems are {rate} Hz")
        gap = n - mix.shape[1]
        if rate * 0.02 <= gap <= rate * 2:
            from .alignment import extra_span, remove_span

            total = np.zeros((2, n), dtype=np.float32)
            for a in stems.values():
                total[:, :a.shape[1]] += a
            splice = extra_span(total, mix, rate)
            if splice is not None:
                start, frames = splice
                stems = {k: remove_span(v, start, frames, mix.shape[1], rate) for k, v in stems.items()}
                alignment = {"start_frame": start, "removed_frames": frames}
                log(f"Aligned stems to the master: removed {frames / rate * 1000:.1f} ms of extra stem audio "
                    f"at {start / rate:.2f} s before building the residual.")
        if alignment is None and abs(gap) > rate // 10:
            log(f"Note: the original is {mix.shape[1] / rate:.2f} s and the stems {n / rate:.2f} s; "
                "the residual will carry the difference.")
        n = mix.shape[1]
    stems = {k: fit_length(v, n) for k, v in stems.items()}
    cache = Path(params["project_dir"]) / "cache" / "ingest"
    cache.mkdir(parents=True, exist_ok=True)
    out = []
    for name, a in stems.items():
        f = cache / (re.sub(r"[^A-Za-z0-9 _-]", "_", name).strip().replace(" ", "_").lower() + ".wav")
        wavio.write_float(f, a, rate)
        out.append({"name": name, "file": f.name, "sha256": wavio.sha256_file(f)})
    progress(1.0)
    log(f"Read {len(files)} stems from {folder.name}" + (" and the original mix." if original else
        "; no original given, so the original is taken to be the sum of all stems."))
    manifest = {"mode": "ingest", "rate": rate, "frames": n, "input": str(folder), "original": original,
                "stems": out, "cache_dir": str(cache)}
    if alignment is not None:
        manifest["alignment"] = alignment
    return manifest
