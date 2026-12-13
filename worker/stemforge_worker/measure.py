"""Phase 3: measure one rendered file with the analysis engine's own tools.

The auto-mix renders an excerpt through the DSP core and asks here how it
sounds where its rules can't predict it: the long-term spectrum after the
stem processing, and what AAC and Opus do to it. Kept apart from
analysis.py so it doesn't change the analysis cache key.
"""
import math

import numpy as np

from . import analysis as A
from . import wavio


def measure_file(path, ffmpeg=None, codec=False, codecs=None):
    """codecs: ids from analysis.CODECS / MORE_CODECS; None = the analysis's two."""
    x, rate = wavio.read(path)
    x = np.asarray(x, dtype=np.float64)
    hop = int(round(rate * A.FRAME_S))
    n = max(1, int(math.ceil(x.shape[1] / hop)))
    st = A.band_stats(x, rate, hop, n)
    integrated, lra, _ = A.loudness(x, rate, hop, n)
    mono = x.mean(axis=0)
    bands = {}
    for k, (bid, _, _, _) in enumerate(A.BANDS):
        bands[bid] = A._rs(A._db(float(np.mean(st["P"][k]))), 2)
    bands[A.FOCUS[0]] = A._rs(A._db(float(np.mean(st["P"][len(A.BANDS)]))), 2)
    out = {
        "rate": rate, "frames": int(x.shape[1]),
        "lufs_integrated": A._rs(integrated, 2), "lra_lu": A._rs(lra, 2),
        "true_peak_dbtp": A._rs(A.true_peak(x), 2),
        "bands_db": bands,
        "spectrum": A.spectrum_points(st["ltas"], st["freqs"], rate),
    }
    if codec and ffmpeg:
        table = {c[0]: c for c in A.CODECS + A.MORE_CODECS}
        chosen = None if codecs is None else [table[c] for c in codecs if c in table]
        out["codec"] = A.codec_damage(ffmpeg, x, rate, A.onsets(mono, rate), st, chosen)
    return out


def codec_roundtrip(path, out, codec, ffmpeg, timeout=900):
    """Phase 4's codec preview: encode a rendered master with the user's
    ffmpeg, decode it, line it up with the original sample for sample (the
    encoder's priming delay removed) and write it as a float WAV of the same
    length, so the app can switch to it mid-song."""
    import tempfile
    x, rate = wavio.read(path)
    x = np.asarray(x, dtype=np.float64)
    table = {c[0]: c for c in A.CODECS + A.MORE_CODECS}
    if codec not in table:
        raise ValueError(f"unknown codec {codec}")
    _, label, enc, ext = table[codec]
    with tempfile.TemporaryDirectory() as tmp:
        y, size = A._roundtrip(ffmpeg, path, rate, enc, ext, tmp, timeout=timeout)
    d = A._align(x, y, rate)
    y = y[:, d:] if d >= 0 else np.pad(y, ((0, 0), (-d, 0)))
    n = x.shape[1]
    y = y[:, :n] if y.shape[1] >= n else np.pad(y, ((0, 0), (0, n - y.shape[1])))
    wavio.write_float(out, y.astype(np.float32), rate)
    hop = int(round(rate * A.FRAME_S))
    frames = max(1, int(math.ceil(n / hop)))
    integrated, _, _ = A.loudness(y, rate, hop, frames)
    return {"path": out, "codec": codec, "label": label, "delay_samples": int(d),
            "kbps": round(size * 8 / (n / rate) / 1000, 1),
            "lufs_integrated": A._rs(integrated, 2), "true_peak_dbtp": A._rs(A.true_peak(y), 2)}
