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
