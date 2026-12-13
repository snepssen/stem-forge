# Stem Forge worker — MIT licence.
#
# One JSON object per line on stdin/stdout. stdout carries protocol lines
# only; stderr is for humans. Events a request may emit before its result:
#   {"id": n, "event": "progress", "fraction": 0..1, "stage": "..."}
#   {"id": n, "event": "log", "line": "..."}            (the decision log)
import json
import math
import platform
import sys
import traceback
import warnings
from pathlib import Path

from . import VERSION

_real_stdout = sys.stdout


def send(obj):
    _real_stdout.write(json.dumps(obj, sort_keys=True, separators=(",", ":"), allow_nan=False) + "\n")
    _real_stdout.flush()


def _clean(o):
    """JSON has no NaN/inf; numpy scalars are not JSON."""
    if isinstance(o, dict):
        return {k: _clean(v) for k, v in o.items()}
    if isinstance(o, (list, tuple)):
        return [_clean(v) for v in o]
    if hasattr(o, "item") and not isinstance(o, (str, bytes)):
        o = o.item()
    if isinstance(o, float) and not math.isfinite(o):
        return None
    return o


def m_hello(p, ctx):
    return {"worker": "stemforge-worker", "version": VERSION, "python": platform.python_version(),
            "platform": f"{platform.system()} {platform.machine()}", "methods": sorted(METHODS)}


def m_list_models(p, ctx):
    from . import registry
    bench = registry.benchmarks()
    return {"models": [registry.status(p["models_dir"], m, bench["models"]) for m in registry.load_registry(p["models_dir"])],
            "license_classes": registry.license_classes(), "revision": registry.current_revision(),
            "benchmark": {k: bench.get(k) for k in ("machine", "material", "note")}}


PERMISSIVE_IDS = {"MIT", "BSD-2-Clause", "BSD-3-Clause", "0BSD", "Apache-2.0", "LLVM-exception", "BSL-1.0", "ISC",
                  "Zlib", "CC0-1.0", "PSF-2.0", "Unlicense", "Python-2.0"}
PERMISSIVE_CLASSIFIERS = {"MIT License": "MIT", "BSD License": "BSD", "Apache Software License": "Apache-2.0",
                          "Python Software Foundation License": "PSF-2.0", "ISC License (ISCL)": "ISC",
                          "zlib/libpng License": "Zlib", "The Unlicense (Unlicense)": "Unlicense"}


def _package_license(dist):
    """(licence text, permissive?) from the package's own metadata."""
    import re
    m = dist.metadata
    expr = m.get("License-Expression")
    if expr:
        ids = set(re.findall(r"[A-Za-z0-9.+-]+", expr)) - {"AND", "OR", "WITH"}
        return expr, ids <= PERMISSIVE_IDS
    names = [c.split(" :: ")[-1] for c in m.get_all("Classifier") or [] if c.startswith("License ::")]
    if names:
        mapped = [PERMISSIVE_CLASSIFIERS.get(n) for n in names]
        return " AND ".join(x or n for x, n in zip(mapped, names)), all(mapped)
    text = (m.get("License") or "").strip().splitlines()
    first = text[0] if text else ""
    return first or "unknown", first in PERMISSIVE_IDS


def m_runtime_info(p, ctx):
    """What the separation runtime is made of: Python and every installed
    package, each with the licence its own metadata declares."""
    import importlib.metadata as md
    pkgs = []
    for d in sorted(md.distributions(), key=lambda d: d.metadata["Name"].lower()):
        lic, ok = _package_license(d)
        pkgs.append({"name": d.metadata["Name"], "version": d.version, "license": lic, "permissive": ok})
    return {"python": platform.python_version(), "python_license": "PSF-2.0", "packages": pkgs,
            "all_permissive": all(x["permissive"] for x in pkgs)}


def m_import_models(p, ctx):
    from . import registry
    return registry.import_models(p["models_dir"], p.get("extra_roots", []), ctx.progress)


def m_download_model(p, ctx):
    from . import download  # the only network code; loaded only here
    return download.download_model(p["models_dir"], p["model"], ctx.progress)


def m_check_updates(p, ctx):
    from . import download  # network code; loaded only here and in download_model
    return download.check_updates(p["url"], p["models_dir"])


def m_devices(p, ctx):
    import torch
    return {"mps": bool(torch.backends.mps.is_available()), "cuda": bool(torch.cuda.is_available()),
            "torch": torch.__version__}


def m_build_project(p, ctx):
    """Mode A (input = a WAV) or B (input = a folder of stems), then cleanup.
    params: input, project_dir, models_dir, original?, vocals_model?,
            instruments_model?, device?, vocals_overlap?, instruments_overlap?"""
    from . import cleanup, pipeline, wavio
    src = Path(p["input"])
    stage = lambda name, lo, hi: (lambda f: ctx.progress(lo + (hi - lo) * f, name))
    if src.is_dir():
        manifest = pipeline.ingest({**p, "stems_dir": str(src)}, stage("Reading stems", 0, 0.3), ctx.log)
        original = wavio.read_stereo(p["original"])[0] if p.get("original") else None
        lo = 0.3
    else:
        manifest = pipeline.separate(p, stage("Separating", 0, 0.85), ctx.log)
        original = wavio.read_stereo(src)[0]
        lo = 0.85
    cache = Path(manifest["cache_dir"])
    raw = {s["name"]: wavio.read(cache / s["file"])[0] for s in manifest["stems"]}
    if original is not None and original.shape[1] != manifest["frames"]:
        original = pipeline.fit_length(original, manifest["frames"])
    result = cleanup.clean(raw, manifest["rate"], original, p["project_dir"], ctx.log, stage("Cleaning up", lo, 1.0))
    return {"source": manifest, "cleanup": result}


def m_analyze_project(p, ctx):
    """Phase 2: analysis.json for a built project.
    params: project_dir, ffmpeg? (the user's own; codec damage is skipped
    without it), force?"""
    from . import analysis
    return analysis.analyze_project(p["project_dir"], p.get("ffmpeg"), ctx.progress, ctx.log, bool(p.get("force")))


def m_measure_audio(p, ctx):
    """Phase 3: loudness, band levels, spectrum and (with codec and the
    user's ffmpeg) codec damage of one rendered WAV. params: path, ffmpeg?, codec?,
    codecs? (ids; default AAC 128 and Opus 160)"""
    from . import measure
    return measure.measure_file(p["path"], p.get("ffmpeg"), bool(p.get("codec")), p.get("codecs"))


def m_codec_roundtrip(p, ctx):
    """Phase 4: a rendered master through one codec and back, aligned.
    params: path, out, codec (aac_128 | opus_160 | mp3_320), ffmpeg"""
    from . import measure
    return measure.codec_roundtrip(p["path"], p["out"], p["codec"], p["ffmpeg"], timeout=p.get("timeout", 900))


def m_analyze_wav(p, ctx):
    from . import wavio
    import numpy as np
    a, rate = wavio.read(p["path"])
    chans = []
    for ch in a:
        peak = float(np.abs(ch).max()) if ch.size else 0.0
        rms = float(np.sqrt(np.mean(ch.astype(np.float64) ** 2))) if ch.size else 0.0
        chans.append({"peak_dbfs": 20 * math.log10(peak) if peak > 0 else None,
                      "rms_dbfs": 20 * math.log10(rms) if rms > 0 else None})
    return {"sample_rate": rate, "frames": int(a.shape[1]), "channels": chans}


METHODS = {"hello": m_hello, "list_models": m_list_models, "runtime_info": m_runtime_info, "import_models": m_import_models,
           "download_model": m_download_model, "check_updates": m_check_updates, "devices": m_devices, "build_project": m_build_project,
           "analyze_project": m_analyze_project, "analyze_wav": m_analyze_wav,
           "measure_audio": m_measure_audio, "codec_roundtrip": m_codec_roundtrip}


class Ctx:
    def __init__(self, rid):
        self.rid = rid
        self._last = -1.0

    def progress(self, f, stage=None):
        f = max(0.0, min(1.0, float(f)))
        if f - self._last >= 0.005 or f >= 1.0:
            self._last = f
            msg = {"id": self.rid, "event": "progress", "fraction": round(f, 4)}
            if stage:
                msg["stage"] = stage
            send(msg)

    def log(self, line):
        print(f"[log] {line}", file=sys.stderr)
        send({"id": self.rid, "event": "log", "line": line})


def main():
    # Anything a library prints must not corrupt the protocol.
    sys.stdout = sys.stderr
    warnings.simplefilter("ignore")
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        rid = None
        try:
            msg = json.loads(line)
            rid = msg.get("id")
            method = METHODS.get(msg.get("method"))
            if method is None:
                raise KeyError(f"unknown method {msg.get('method')!r}")
            send({"id": rid, "result": _clean(method(msg.get("params") or {}, Ctx(rid)))})
        except Exception as exc:
            traceback.print_exc(file=sys.stderr)
            send({"id": rid, "error": {"message": f"{type(exc).__name__}: {exc}"}})
