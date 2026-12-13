# Stem Forge worker — MIT licence.
#
# Phase 2: the analysis engine. Reads a project's stems and writes
# analysis.json, which the auto-mix (Phase 3) decides from and the UI shows.
#
#   per stem, per 100 ms frame: energy in seven bands, short-term loudness,
#     crest factor, stereo width and correlation per band;
#   per stem: onsets, kick hits (drums), integrated loudness and range, a
#     long-term spectrum; vocal pitch range (lowest sustained fundamental);
#   between stems: a masking map (per band, per frame: where two stems both
#     carry significant energy) and the song's sections (where bass and drums
#     come in and drop out);
#   on the mix: translation metrics (sub-only share of the bass, mono-fold
#     loss, codec damage after AAC 128k and Opus 160k through the user's own
#     ffmpeg, run as a separate program).
#
# The mix is the sum of every stem including the residual, which is the
# original to float32 precision (the Phase 1 null test), so the analysis
# needs nothing outside the project folder.
#
# Deterministic: float64 numpy/scipy, no randomness, no threads; every stored
# number is rounded, so the file is byte-identical run to run.
import hashlib
import json
import math
import os
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from scipy import signal

from . import VERSION as WORKER_VERSION
from . import wavio

VERSION = 1
FRAME_S = 0.1
FLOOR_DB = -120.0

BANDS = [("sub", "Sub", 20, 60), ("bass", "Bass", 60, 120), ("low_mid", "Low-mid", 120, 400),
         ("mid", "Mid", 400, 2000), ("presence", "Presence", 2000, 6000),
         ("brilliance", "Brilliance", 6000, 12000), ("air", "Air", 12000, 20000)]
# Not one of the seven bands: where vocals and instruments fight for clarity.
FOCUS = ("vocal_focus", "1–5 kHz", 1000, 5000)
BAND_IDS = [b[0] for b in BANDS]

ORDER = ["vocals", "backing_vocals", "drums", "bass", "melodic", "residual"]
LABEL = {"mix": "Mix", "vocals": "Vocals", "backing_vocals": "Backing Vocals", "drums": "Drums", "bass": "Bass",
         "melodic": "Melodic/Other", "residual": "Residual"}

# Every threshold the analysis decides with, in one place; written into
# analysis.json so a result can always be explained.
T = {
    "band_silent_db": -80.0,          # band power below this: width/correlation undefined
    "active_below_loud_db": 20.0,     # a stem is active when within 20 dB of its loud parts (95th pct)
    "active_floor_db": -60.0,         # ...and above −60 dB in any case
    "min_run_s": 1.5,                 # activity runs and gaps shorter than this are ignored
    "section_smooth_s": 2.0,          # sections look at bass/drums activity on a 2 s scale
    "section_min_run_s": 4.0,         # and ignore entries, exits and gaps shorter than 4 s
    "min_section_s": 4.0,             # shortest section
    "energy_step_db": 6.0,            # a mix rise/drop this large over 2 s marks a section boundary
    "mask_share": 0.1,                # both stems carry ≥ 10 % of the band's energy (≥ −10 dB re total)
    "mask_audible_db": -70.0,         # and the band is audible at all
    "mask_bridge_s": 0.3,             # collisions closer than this are one span
    "onset_delta": 0.15,              # spectral-flux peak above its local median (normalised units)
    "kick_prominence_db": 8.0,        # a kick's low-band peak stands this far above its surroundings
    "kick_range_db": 20.0,            # ...and is within 20 dB of the loudest kicks
    "kick_echo_s": 0.2,               # a peak this soon after a louder kick is its decay, not a hit,
    "kick_echo_db": 6.0,              # unless it is within 6 dB of it (a real double kick)
    "kick_band_hz": [35, 150],
    "yin_threshold": 0.15,
    "pitch_min_hz": 55.0, "pitch_max_hz": 1100.0,
    "sustained_s": 0.15,              # a sustained note: ≥ 150 ms within ±0.35 semitone
    "sustained_total_s": 0.5,         # the lowest/highest note must be held ≥ 0.5 s in total
    "fundamental_db": 15.0,           # a note whose fundamental is 15 dB under its 2nd harmonic is an octave error
    "pitch_reliable_voiced": 0.15,    # below this voiced share (chords, sparse parts) the range is not trusted
    "pre_echo_db": 3.0,               # a hit counts as smeared when the codec adds ≥ 3 dB before it
}
# Pairs and bands the auto-mix looks at first (the brief's examples).
MASK_CHECKS = [("bass", "drums", ["sub", "bass"]), ("bass", "melodic", ["low_mid"]),
               ("vocals", "melodic", [FOCUS[0]])]
CODECS = [("aac_128", "AAC 128 kbit/s", ["-c:a", "aac", "-b:a", "128k"], "m4a"),
          ("opus_160", "Opus 160 kbit/s", ["-c:a", "libopus", "-b:a", "160k", "-vbr", "on"], "opus")]
# Further encodes the auto-mix can check against, for a profile that names them
# (MP3 320 for downloads). The analysis itself measures CODECS only.
MORE_CODECS = [("mp3_320", "MP3 320 kbit/s", ["-c:a", "libmp3lame", "-b:a", "320k"], "mp3")]


# ── small helpers ────────────────────────────────────────────────────────────

def _db(p, floor=FLOOR_DB):
    return np.maximum(10.0 * np.log10(np.maximum(np.asarray(p, np.float64), 1e-30)), floor)


def _r(a, nd=1):
    """A rounded list; NaN/inf become null."""
    out = []
    for v in np.asarray(a, np.float64).tolist():
        out.append(round(v, nd) + 0.0 if math.isfinite(v) else None)
    return out


def _rs(v, nd=1):
    v = float(v)
    return round(v, nd) + 0.0 if math.isfinite(v) else None


def note_name(hz):
    if not hz or hz <= 0:
        return None
    m = int(round(69 + 12 * math.log2(hz / 440.0)))
    return ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"][m % 12] + str(m // 12 - 1)


def _runs(mask):
    """[start, end) index pairs of True runs."""
    m = np.concatenate([[False], np.asarray(mask, bool), [False]])
    d = np.flatnonzero(np.diff(m.astype(np.int8)))
    return list(zip(d[0::2].tolist(), d[1::2].tolist()))


def _clean_runs(mask, min_len):
    """Fill gaps shorter than min_len, then drop runs shorter than min_len."""
    m = np.asarray(mask, bool).copy()
    for a, b in _runs(~m):
        if a > 0 and b < len(m) and b - a < min_len:
            m[a:b] = True
    for a, b in _runs(m):
        if b - a < min_len:
            m[a:b] = False
    return m


# ── frame statistics ─────────────────────────────────────────────────────────

def band_stats(x, rate, hop, n):
    """Per 100 ms frame and band: power (stereo mean, as mean square), mid and
    side power, and L·R cross power. Hann window of ~170 ms (8192 at 44.1/48k)
    centred on each frame, so 20–60 Hz is resolved."""
    nfft = 1 << int(math.ceil(math.log2(0.15 * rate)))
    win = np.hanning(nfft + 1)[:-1]
    norm = 2.0 / (nfft * np.sum(win ** 2))
    freqs = np.fft.rfftfreq(nfft, 1.0 / rate)
    edges = [(lo, min(hi, rate / 2)) for _, _, lo, hi in BANDS] + [FOCUS[2:]]
    sl = [slice(int(np.searchsorted(freqs, lo)), int(np.searchsorted(freqs, hi))) for lo, hi in edges]
    nb = len(sl)
    frames = x.shape[1]
    off = nfft // 2 - hop // 2
    total = n * hop + nfft
    xp = np.zeros((2, total), np.float64)
    xp[:, off:off + frames] = x
    PL, PR, C = (np.zeros((nb, n)) for _ in range(3))
    ltas = np.zeros(len(freqs))
    idx = np.arange(nfft)
    for s in range(0, n, 128):
        e = min(n, s + 128)
        starts = np.arange(s, e) * hop
        segL = xp[0][starts[:, None] + idx] * win
        segR = xp[1][starts[:, None] + idx] * win
        XL, XR = np.fft.rfft(segL, axis=1), np.fft.rfft(segR, axis=1)
        pl, pr = XL.real ** 2 + XL.imag ** 2, XR.real ** 2 + XR.imag ** 2
        c = XL.real * XR.real + XL.imag * XR.imag
        ltas += (pl + pr).sum(axis=0)
        for k, b in enumerate(sl):
            PL[k, s:e] = pl[:, b].sum(axis=1)
            PR[k, s:e] = pr[:, b].sum(axis=1)
            C[k, s:e] = c[:, b].sum(axis=1)
    PL *= norm
    PR *= norm
    C *= norm
    P = (PL + PR) / 2
    PM = (PL + PR + 2 * C) / 4
    PS = np.maximum((PL + PR - 2 * C) / 4, 0)
    return {"P": P, "PM": PM, "PS": PS, "C": C, "PL": PL, "PR": PR,
            "ltas": ltas * norm / (2 * max(n, 1)), "freqs": freqs}


def spectrum_points(ltas, freqs, rate):
    """Long-term spectrum in 1/6-octave bands from 20 Hz to 20 kHz."""
    hz, db = [], []
    f = 20.0
    while f < min(20000.0, rate / 2):
        lo, hi = f / 2 ** (1 / 12), f * 2 ** (1 / 12)
        m = (freqs >= lo) & (freqs < hi)
        if m.any():
            hz.append(round(f, 1))
            # power per Hz, so bands of different widths compare
            db.append(_rs(_db(ltas[m].sum() / (hi - lo)), 1))
        f *= 2 ** (1 / 6)
    return {"hz": hz, "db": db}


def level_stats(x, hop, n):
    """Per frame: mean-square level (stereo mean) and crest factor."""
    xp = np.zeros((2, n * hop))
    xp[:, :x.shape[1]] = x
    b = xp.reshape(2, n, hop)
    ms = np.mean(b * b, axis=(0, 2))
    peak = np.max(np.abs(b), axis=(0, 2))
    level = _db(ms)
    crest = np.where(ms > 1e-9, 20 * np.log10(np.maximum(peak, 1e-15)) - 10 * np.log10(np.maximum(ms, 1e-30)), np.nan)
    return level, crest, float(np.max(np.abs(x))) if x.size else 0.0


# ── loudness (ITU-R BS.1770-4 / EBU R 128) ───────────────────────────────────

def k_weighting(rate):
    """The BS.1770 pre-filter and RLB high-pass for any sample rate (the
    48 kHz coefficients of the standard, re-derived from their analogue
    prototypes)."""
    G, f0, Q = 3.999843853973347, 1681.974450955533, 0.7071752369554196
    K = math.tan(math.pi * f0 / rate)
    Vh = 10 ** (G / 20)
    Vb = Vh ** 0.4996667741545416
    a0 = 1 + K / Q + K * K
    shelf = [(Vh + Vb * K / Q + K * K) / a0, 2 * (K * K - Vh) / a0, (Vh - Vb * K / Q + K * K) / a0,
             1.0, 2 * (K * K - 1) / a0, (1 - K / Q + K * K) / a0]
    f0, Q = 38.13547087602444, 0.5003270373238773
    K = math.tan(math.pi * f0 / rate)
    a0 = 1 + K / Q + K * K
    hp = [1.0, -2.0, 1.0, 1.0, 2 * (K * K - 1) / a0, (1 - K / Q + K * K) / a0]
    return np.array([shelf, hp])


def loudness(x, rate, hop, n):
    """Integrated loudness, loudness range, and short-term loudness per frame
    (a 3 s window centred on the frame)."""
    y = signal.sosfilt(k_weighting(rate), x.astype(np.float64), axis=1)
    yp = np.zeros((2, n * hop))
    yp[:, :y.shape[1]] = y
    z = np.sum(np.mean(yp.reshape(2, n, hop) ** 2, axis=2), axis=0)    # Σ channels of 100 ms mean squares
    cs = np.concatenate([[0.0], np.cumsum(z)])

    def window(i0, i1):
        i0, i1 = np.maximum(i0, 0), np.minimum(i1, n)
        return (cs[i1] - cs[i0]) / np.maximum(i1 - i0, 1)

    lk = lambda m: -0.691 + 10 * np.log10(np.maximum(m, 1e-30))
    i = np.arange(n)
    short = lk(window(i - 15, i + 15))
    # integrated: 400 ms blocks, 75 % overlap, absolute and relative gates
    j = np.arange(max(n - 3, 1))
    m4 = window(j, j + 4)
    l4 = lk(m4)
    g = m4[l4 > -70]
    integrated = None
    if g.size:
        rel = lk(np.mean(g)) - 10
        g2 = m4[(l4 > -70) & (l4 > rel)]
        integrated = float(lk(np.mean(g2))) if g2.size else None
    # loudness range (EBU Tech 3342): 3 s windows every 100 ms
    j = np.arange(max(n - 29, 1))
    m30 = window(j, j + 30)
    l30 = lk(m30)
    g = m30[l30 > -70]
    lra = None
    if g.size:
        g2 = l30[(l30 > -70) & (l30 > lk(np.mean(g)) - 20)]
        if g2.size:
            lra = float(np.percentile(g2, 95) - np.percentile(g2, 10))
    return integrated, lra, short


def true_peak(x):
    """dBTP: 4× oversampled peak (BS.1770-4 annex 2)."""
    peak = 0.0
    C, M = 1 << 18, 64
    for ch in x:
        n = len(ch)
        for s in range(0, n, C):
            a, b = max(0, s - M), min(n, s + C + M)
            up = signal.resample_poly(ch[a:b].astype(np.float64), 4, 1)
            keep = up[(s - a) * 4:(min(n, s + C) - a) * 4]
            if keep.size:
                peak = max(peak, float(np.max(np.abs(keep))))
    return 20 * math.log10(peak) if peak > 0 else None


# ── onsets, kicks, transients ────────────────────────────────────────────────

def onsets(mono, rate):
    """Spectral-flux onsets: [[seconds, strength 0..1], …]."""
    hop = rate // 100                       # 10 ms
    nfft = 2048 if rate <= 48000 else 4096
    win = np.hanning(nfft + 1)[:-1]
    F = len(mono) // hop
    if F < 3:
        return []
    xp = np.zeros(F * hop + nfft)
    xp[nfft // 2:nfft // 2 + len(mono)] = mono
    flux = np.zeros(F)
    lvl = np.zeros(F)
    prev = None
    idx = np.arange(nfft)
    for s in range(0, F, 512):
        e = min(F, s + 512)
        seg = xp[(np.arange(s, e) * hop)[:, None] + idx]
        lvl[s:e] = np.mean(seg[:, nfft // 2 - hop // 2: nfft // 2 + hop // 2] ** 2, axis=1)
        S = np.log1p(100 * np.abs(np.fft.rfft(seg * win, axis=1)))
        D = np.diff(S, axis=0, prepend=S[:1] if prev is None else prev[None])
        flux[s:e] = np.maximum(D, 0).sum(axis=1)
        prev = S[-1]
    ref = np.percentile(flux, 99)
    if ref <= 0:
        return []
    nov = flux / ref
    thr = signal.medfilt(nov, 51) + T["onset_delta"]
    loud = 10 * np.log10(np.maximum(lvl, 1e-30)) > -50
    pk, _ = signal.find_peaks(np.where(loud, nov - thr, -1), height=0, distance=5)
    return [[round(p * hop / rate, 3), round(float(min(nov[p], 9.99)), 2)] for p in pk]


def _band_env(mono, rate, lo, hi):
    """1 ms energy envelope (dB) of a zero-phase band-pass."""
    sos = signal.butter(4, [lo, hi], "bandpass", fs=rate, output="sos")
    y = signal.sosfiltfilt(sos, mono)
    b = rate // 1000
    k = len(y) // b
    return 10 * np.log10(np.mean(y[:k * b].reshape(k, b) ** 2, axis=1) + 1e-20)


def kicks(drums_mono, rate):
    """Kick hits in the drums stem: [[seconds, level dB, punch dB], …].
    Punch: the hit's first 30 ms against the 60–200 ms after it."""
    lo, hi = T["kick_band_hz"]
    env = _band_env(drums_mono, rate, lo, hi)
    if env.size < 300:
        return []
    ref = np.percentile(env, 99.5)
    pk, _ = signal.find_peaks(env, prominence=T["kick_prominence_db"], height=ref - T["kick_range_db"], distance=100)
    out = []
    keep = []
    for p in pk:
        if keep and p - keep[-1] < T["kick_echo_s"] * 1000 and env[p] < env[keep[-1]] - T["kick_echo_db"]:
            continue
        keep.append(p)
    for p in keep:
        a = max(0, p - 40)
        rise = np.diff(env[a:p + 1])
        t = a + (int(np.argmax(rise)) if rise.size else 0)
        head = env[t:t + 30]
        tail = env[t + 60:t + 200]
        punch = float(np.max(head) - 10 * np.log10(np.mean(10 ** (tail / 10)))) if tail.size else float("nan")
        out.append([round(t / 1000, 3), _rs(env[p]), _rs(punch)])
    return out


# ── vocal pitch (YIN) ────────────────────────────────────────────────────────

def pitch_track(mono, rate):
    """YIN at 16 kHz, 10 ms hop: f0 in Hz or NaN per 10 ms."""
    g = math.gcd(rate, 16000)
    y = signal.resample_poly(mono.astype(np.float64), 16000 // g, rate // g)
    sr, W, hop = 16000, 800, 160
    tmin, tmax = int(sr / T["pitch_max_hz"]), int(math.ceil(sr / T["pitch_min_hz"]))
    L = W + tmax + 1
    F = max(0, (len(y) - L) // hop)
    f0 = np.full(F, np.nan)
    if F == 0:
        return f0, hop / sr, y
    nfft = 1 << int(math.ceil(math.log2(L + W)))
    gate = np.percentile(np.sqrt(np.mean(y.reshape(-1)[: (len(y) // hop) * hop].reshape(-1, hop) ** 2, axis=1)) + 1e-12, 95) * 10 ** (-35 / 20)
    idx = np.arange(L)
    taus = np.arange(tmax + 1)
    for s in range(0, F, 1024):
        e = min(F, s + 1024)
        fr = y[(np.arange(s, e) * hop)[:, None] + idx]
        A = np.fft.rfft(fr[:, :W], nfft, axis=1)
        B = np.fft.rfft(fr, nfft, axis=1)
        r = np.fft.irfft(np.conj(A) * B, nfft, axis=1)[:, :tmax + 1]
        sq = np.concatenate([np.zeros((e - s, 1)), np.cumsum(fr ** 2, axis=1)], axis=1)
        e1 = sq[:, W:W + 1]
        e2 = sq[:, taus + W] - sq[:, taus]
        d = np.maximum(e1 + e2 - 2 * r, 0)
        d[:, 0] = 0
        cm = np.cumsum(d[:, 1:], axis=1)
        dn = np.ones_like(d)
        dn[:, 1:] = d[:, 1:] * np.arange(1, tmax + 1) / np.maximum(cm, 1e-20)
        rms = np.sqrt(e1[:, 0] / W)
        for i in range(e - s):
            if rms[i] < gate:
                continue
            row = dn[i]
            below = np.flatnonzero(row[tmin:] < T["yin_threshold"])
            if below.size:
                t = tmin + below[0]
                while t + 1 <= tmax and row[t + 1] < row[t]:
                    t += 1
            else:
                continue
            if 1 <= t < tmax:
                a, b, c = row[t - 1], row[t], row[t + 1]
                den = a - 2 * b + c
                t = t + (0.5 * (a - c) / den if den > 0 else 0)
            f0[s + i] = sr / t
    return f0, hop / sr, y


def _harmonic_db(y, sr, a, b, f):
    """Level of the strongest bin within ±3 % of f in y[a:b]."""
    seg = y[a:b]
    if seg.size < 64:
        return -200.0
    nfft = max(1 << int(math.ceil(math.log2(seg.size))), 16384)
    X = np.abs(np.fft.rfft(seg * np.hanning(seg.size), nfft))
    fr = np.fft.rfftfreq(nfft, 1.0 / sr)
    m = (fr >= f * 0.97) & (fr <= f * 1.03)
    return 20 * math.log10(X[m].max() + 1e-20) if m.any() else -200.0


def pitch_range(mono, rate, n):
    f0, step, y16 = pitch_track(mono, rate)
    voiced = np.isfinite(f0)
    out = {"voiced_share": _rs(voiced.mean() if f0.size else 0, 3)}
    # per 100 ms frame: the median of voiced 10 ms values, when at least half are voiced
    per = int(round(FRAME_S / step))
    track = []
    for i in range(n):
        seg = f0[i * per:(i + 1) * per]
        v = seg[np.isfinite(seg)]
        track.append(_rs(np.median(v), 1) if seg.size and v.size * 2 >= per else None)
    out["track_hz"] = track
    if voiced.sum() < 20:
        out.update(lowest_sustained_hz=None, highest_sustained_hz=None, median_hz=None, sustained=[])
        return out
    semis = 12 * np.log2(np.where(voiced, f0, 1.0) / 440.0)
    # sustained notes: runs of voiced frames that stay within ±0.35 semitone
    notes = []
    min_len = int(round(T["sustained_s"] / step))
    for a, b in _runs(voiced):
        i = a
        while i < b:
            j = i + 1
            while j < b and abs(semis[j] - np.median(semis[i:j])) <= 0.35:
                j += 1
            if j - i >= min_len:
                f = float(np.median(f0[i:j]))
                sa, sb = i * 160, j * 160 + 800
                # YIN's usual mistake is an octave too low: the period of the
                # 2nd harmonic's pattern. Then there is no energy at f itself.
                if 2 * f < 8000 and _harmonic_db(y16, 16000, sa, sb, f) < _harmonic_db(y16, 16000, sa, sb, 2 * f) - T["fundamental_db"]:
                    f *= 2
                notes.append((f, (j - i) * step, i * step))
            i = j
    out["median_hz"] = _rs(np.median(f0[voiced]), 1)
    out["reliable"] = bool(out["voiced_share"] >= T["pitch_reliable_voiced"])
    if not notes:
        out.update(lowest_sustained_hz=None, highest_sustained_hz=None)
        return out
    notes.sort()
    out["sustained"] = [[_rs(f, 1), _rs(t, 2), _rs(d, 2)] for f, d, t in sorted(notes, key=lambda x: x[2])]
    hz = np.array([x[0] for x in notes])
    dur = np.array([x[1] for x in notes])

    def held(i):    # total time held within a semitone of note i
        return dur[np.abs(12 * np.log2(hz / hz[i])) <= 1.0].sum()

    need = T["sustained_total_s"]
    lo = next((hz[i] for i in range(len(hz)) if held(i) >= need), hz[0])
    hi = next((hz[i] for i in reversed(range(len(hz))) if held(i) >= need), hz[-1])
    out.update(lowest_sustained_hz=_rs(lo, 1), lowest_note=note_name(lo),
               highest_sustained_hz=_rs(hi, 1), highest_note=note_name(hi),
               median_note=note_name(out["median_hz"]),
               range_semitones=_rs(12 * math.log2(hi / lo), 1))
    return out


# ── between stems ────────────────────────────────────────────────────────────

def _smooth_db(level_db, w):
    """Moving average of power (not of dB: digital silence between drum hits
    would drag a dB average to the floor)."""
    return _db(np.convolve(10 ** (np.asarray(level_db) / 10), np.ones(w) / w, mode="same"))


def activity(level_db):
    smooth = _smooth_db(level_db, 5)
    loud = np.percentile(level_db, 95)
    on = smooth >= max(loud - T["active_below_loud_db"], T["active_floor_db"])
    return _clean_runs(on, int(round(T["min_run_s"] / FRAME_S)))


def masking(stats, active, groups):
    """Per pair of stems and per band: where both carry ≥ 10 % of the band's
    energy while it is audible. Strength = quieter/louder (1 = equally loud)."""
    ids = BAND_IDS + [FOCUS[0]]
    total = sum(stats[g]["P"] for g in groups)
    audible = _db(total) >= T["mask_audible_db"]
    min_span = int(round(T["mask_bridge_s"] / FRAME_S))
    pairs = []
    for i, a in enumerate(groups):
        for b in groups[i + 1:]:
            bands = {}
            for k, bid in enumerate(ids):
                if bid == FOCUS[0] and not ({a, b} & {"vocals", "backing_vocals"}):
                    continue
                pa, pb, tot = stats[a]["P"][k], stats[b]["P"][k], total[k]
                share_a, share_b = pa / np.maximum(tot, 1e-30), pb / np.maximum(tot, 1e-30)
                hit = audible[k] & active[a] & active[b] & (share_a >= T["mask_share"]) & (share_b >= T["mask_share"])
                # bridge short gaps, but keep short collisions: a kick
                # against the bass lasts one hit
                gaps = ~hit
                for ga, gb in _runs(gaps):
                    if ga > 0 and gb < len(hit) and gb - ga < min_span:
                        hit[ga:gb] = True
                n_aud = int(audible[k].sum())
                if not hit.any() or n_aud == 0:
                    continue
                strength = np.minimum(pa, pb) / np.maximum(np.maximum(pa, pb), 1e-30)
                spans = [[_rs(s * FRAME_S, 1), _rs(e * FRAME_S, 1), _rs(strength[s:e].mean(), 2)] for s, e in _runs(hit)]
                bands[bid] = {"share": _rs(hit.sum() / n_aud, 3), "strength": _rs(strength[hit].mean(), 2), "spans": spans}
            if bands:
                pairs.append({"a": a, "b": b, "bands": bands})
    return pairs


def kick_bass(drums_mono, bass_mono, rate, kick_list):
    """At each kick: the bass's energy in the kick band against the kick's."""
    if not kick_list or bass_mono is None:
        return None
    lo, hi = T["kick_band_hz"]
    ek, eb = _band_env(drums_mono, rate, lo, hi), _band_env(bass_mono, rate, lo, hi)
    rel = []
    for t, _, _ in kick_list:
        i = int(round(t * 1000))
        k, b = ek[i:i + 50], eb[i:i + 50]
        if k.size:
            rel.append(10 * np.log10(np.mean(10 ** (b / 10)) / np.mean(10 ** (k / 10))))
    rel = np.array(rel)
    return {"kicks": len(rel), "bass_to_kick_db_median": _rs(np.median(rel)),
            "colliding_share": _rs(np.mean(rel > -6), 3),
            "note": "bass energy in the kick band during each kick's first 50 ms, relative to the kick; colliding when the bass is within 6 dB"}


def section_activity(level_db):
    """Activity on the scale of song sections: 2 s smoothing, and nothing
    shorter than 4 s (a fill or a one-bar gap is not a section)."""
    smooth = _smooth_db(level_db, int(round(T["section_smooth_s"] / FRAME_S)))
    loud = np.percentile(level_db, 95)
    thr = max(loud - T["active_below_loud_db"], T["active_floor_db"])
    on = _clean_runs(smooth >= thr, int(round(T["section_min_run_s"] / FRAME_S)))
    # the smoothing blurs each edge by up to a second: put it back on the
    # first (last) frame that is itself loud enough
    lv = np.asarray(level_db)
    w = int(round(T["section_smooth_s"] / FRAME_S))
    out = np.zeros_like(on)
    for a, b in _runs(on):
        loud_a = np.flatnonzero(lv[a:min(len(lv), a + w)] >= thr)
        loud_b = np.flatnonzero(lv[max(0, b - w):b] >= thr)
        a2 = a + int(loud_a[0]) if loud_a.size else a
        b2 = max(0, b - w) + int(loud_b[-1]) + 1 if loud_b.size else b
        out[a2:max(a2, b2)] = True
    return out


SECTION_TITLE = {"intro": "Intro", "full": "Full", "breakdown": "Breakdown", "outro": "Outro", "section": "Part"}


def sections(levels, mix_level, n):
    """Events (stems coming in and dropping out, big energy steps) and the
    sections between them. A section is Full while bass and drums both play;
    before the first Full it is the Intro, after the last the Outro, and in
    between a Breakdown."""
    present = [g for g in ("drums", "bass", "vocals", "backing_vocals", "melodic") if g in levels
               and levels[g].max() > T["active_floor_db"]]
    sact = {g: section_activity(levels[g]) for g in present}
    events = []
    for g in present:
        for a, b in _runs(sact[g]):
            if a > 0:
                events.append({"t": _rs(a * FRAME_S, 1), "stem": g, "kind": "in"})
            if b < n:
                events.append({"t": _rs(b * FRAME_S, 1), "stem": g, "kind": "out"})
    sm = _smooth_db(mix_level, 5)
    w = 20
    steps = []
    if n > 2 * w:
        cs = np.concatenate([[0.0], np.cumsum(sm)])
        i = np.arange(w, n - w)
        step = (cs[i + w] - cs[i]) / w - (cs[i] - cs[i - w]) / w
        for sign, kind in ((1, "rise"), (-1, "drop")):
            pk, _ = signal.find_peaks(sign * step, height=T["energy_step_db"], distance=40)
            for p in pk:
                events.append({"t": _rs((p + w) * FRAME_S, 1), "stem": "mix", "kind": kind, "db": _rs(step[p], 1)})
                steps.append(p + w)
    events.sort(key=lambda e: (e["t"], e["stem"]))

    key = [g for g in ("drums", "bass") if g in sact]
    min_len = int(round(T["min_section_s"] / FRAME_S))
    if key:
        state = np.all([sact[g] for g in key], axis=0)
        cuts = [a for a, _ in _runs(state)] + [b for _, b in _runs(state)]
    else:
        cuts = steps
    bounds = [0]
    for c in sorted(set(cuts)):
        if c - bounds[-1] >= min_len and n - c >= min_len:
            bounds.append(c)
    bounds.append(n)
    segs = []
    for a, b in zip(bounds[:-1], bounds[1:]):
        full = bool(key) and all(sact[g][a:b].mean() > 0.5 for g in key)
        segs.append([a, b, full])
    fulls = [i for i, sg in enumerate(segs) if sg[2]]
    out = []
    for i, (a, b, full) in enumerate(segs):
        if not key:
            kind = "section"
        elif full:
            kind = "full"
        elif not fulls or i < fulls[0]:
            kind = "intro"
        elif i > fulls[-1]:
            kind = "outro"
        else:
            kind = "breakdown"
        if out and out[-1]["kind"] == kind and kind != "section":
            out[-1]["_b"] = b
        else:
            out.append({"kind": kind, "_a": a, "_b": b})
    for i, sc in enumerate(out):
        a, b = sc.pop("_a"), sc.pop("_b")
        sc["title"] = SECTION_TITLE[sc["kind"]] + (f" {i + 1}" if sc["kind"] == "section" else "")
        sc["start"], sc["end"] = _rs(a * FRAME_S, 1), _rs(b * FRAME_S, 1)
        sc["active"] = [g for g in present if sact[g][a:b].mean() > 0.5]
        sc["partly"] = [g for g in present if 0.15 <= sact[g][a:b].mean() <= 0.5]
        sc["level_db"] = _rs(10 * np.log10(np.mean(10 ** (mix_level[a:b] / 10))), 1)
    return events, out


# ── translation metrics on the mix ───────────────────────────────────────────

def mono_fold(st):
    """dB lost when the stereo mix is folded to mono, overall and per band
    (0 = nothing lost; −3 = the channels are unrelated; very negative =
    out of phase)."""
    out = {}
    for k, bid in enumerate(BAND_IDS):
        e_st, e_m = st["P"][k].sum(), st["PM"][k].sum()
        out[bid] = _rs(10 * math.log10(max(e_m, 1e-30) / e_st), 1) if e_st > 1e-12 else None
    e_st, e_m = st["P"][:len(BANDS)].sum(), st["PM"][:len(BANDS)].sum()
    return {"overall_db": _rs(10 * math.log10(max(e_m, 1e-30) / max(e_st, 1e-30)), 1), "bands_db": out}


def _ffmpeg_version(ffmpeg):
    try:
        r = subprocess.run([ffmpeg, "-hide_banner", "-version"], capture_output=True, text=True, timeout=20)
        return r.stdout.splitlines()[0] if r.returncode == 0 and r.stdout else None
    except (OSError, subprocess.SubprocessError):
        return None


def _roundtrip(ffmpeg, src, rate, enc, ext, tmp, timeout=900):
    out = os.path.join(tmp, "coded." + ext)
    base = [ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error"]
    subprocess.run(base + ["-y", "-i", src, "-map_metadata", "-1", "-fflags", "+bitexact", "-flags:a", "+bitexact",
                           "-threads", "1", *enc, out], check=True, capture_output=True, timeout=timeout)
    r = subprocess.run(base + ["-i", out, "-f", "f32le", "-acodec", "pcm_f32le", "-ac", "2", "-ar", str(rate), "-"],
                       check=True, capture_output=True, timeout=timeout)
    y = np.frombuffer(r.stdout, "<f4").reshape(-1, 2).T.astype(np.float64)
    return y, os.path.getsize(out)


def _align(x, y, rate):
    """Integer delay of y against x, from the loudest 10 s."""
    xm, ym = x.mean(axis=0), y.mean(axis=0)
    seg = int(10 * rate)
    if len(xm) <= seg + 8192:
        a = 0
        seg = min(len(xm), len(ym)) - 4096
    else:
        hop = rate
        e = [np.sum(xm[i:i + seg] ** 2) for i in range(0, len(xm) - seg - 4096, hop)]
        a = int(np.argmax(e)) * hop
    if seg <= 0:
        return 0
    u, v = xm[a:a + seg], ym[a:a + seg + 4096]
    nfft = 1 << int(math.ceil(math.log2(len(u) + len(v))))
    c = np.fft.irfft(np.conj(np.fft.rfft(u, nfft)) * np.fft.rfft(v, nfft), nfft)
    lags = np.concatenate([c[:4097], c[-4096:]])
    k = int(np.argmax(lags))
    return k if k <= 4096 else k - 8193


def _stft_band_mag(x, rate, nfft=2048, hop=512):
    """Magnitude spectra (mono) for band-wise codec comparison."""
    m = x.mean(axis=0)
    F = len(m) // hop
    win = np.hanning(nfft + 1)[:-1]
    xp = np.zeros(F * hop + nfft)
    xp[:len(m)] = m
    idx = np.arange(nfft)
    for s in range(0, F, 1024):
        e = min(F, s + 1024)
        yield s, np.abs(np.fft.rfft(xp[(np.arange(s, e) * hop)[:, None] + idx] * win, axis=1))


def codec_damage(ffmpeg, mix, rate, onset_list, ref_bands_p, codecs=None):
    """Encode the mix with AAC and Opus through the user's ffmpeg, decode it,
    and compare. Lower damage is better everywhere."""
    results = []
    with tempfile.TemporaryDirectory(prefix="stemforge-codec-") as tmp:
        src = os.path.join(tmp, "mix.wav")
        wavio.write_float(src, mix.astype(np.float32), rate)
        tp_x = true_peak(mix)
        freqs = np.fft.rfftfreq(2048, 1.0 / rate)
        sl = [slice(int(np.searchsorted(freqs, lo)), int(np.searchsorted(freqs, min(hi, rate / 2)))) for _, _, lo, hi in BANDS]
        hp = signal.butter(4, 2000, "highpass", fs=rate, output="sos")
        xh = signal.sosfiltfilt(hp, mix.mean(axis=0))
        for cid, label, enc, ext in (CODECS if codecs is None else codecs):
            try:
                y, size = _roundtrip(ffmpeg, src, rate, enc, ext, tmp)
            except (OSError, subprocess.SubprocessError) as e:
                err = getattr(e, "stderr", b"") or b""
                results.append({"id": cid, "label": label, "available": False,
                                "reason": (err.decode(errors="replace").strip().splitlines() or [str(e)])[-1]})
                continue
            d = _align(mix, y, rate)
            y = y[:, d:] if d >= 0 else np.concatenate([np.zeros((2, -d)), y], axis=1)
            n = min(mix.shape[1], y.shape[1])
            x2, y2 = mix[:, :n], y[:, :n]
            # spectra: per band, the change in level and the error (|Y|−|X|) below the signal
            sig = np.zeros(len(BANDS))
            err = np.zeros(len(BANDS))
            pow_y = np.zeros(len(BANDS))
            ltx = np.zeros(len(freqs))
            lty = np.zeros(len(freqs))
            for (s, X), (_, Y) in zip(_stft_band_mag(x2, rate), _stft_band_mag(y2, rate)):
                ltx += np.sum(X ** 2, axis=0)
                lty += np.sum(Y ** 2, axis=0)
                for k, b in enumerate(sl):
                    sig[k] += np.sum(X[:, b] ** 2)
                    pow_y[k] += np.sum(Y[:, b] ** 2)
                    err[k] += np.sum((Y[:, b] - X[:, b]) ** 2)
            change = {bid: (_rs(10 * math.log10(max(pow_y[k], 1e-30) / sig[k]), 1) if sig[k] > 1e-9 else None) for k, bid in enumerate(BAND_IDS)}
            noise = {bid: (_rs(10 * math.log10(max(err[k], 1e-30) / sig[k]), 1) if sig[k] > 1e-9 else None) for k, bid in enumerate(BAND_IDS)}
            mid = [k for k, bid in enumerate(BAND_IDS) if bid in ("mid", "presence", "brilliance")]
            score = 10 * math.log10(max(err[mid].sum(), 1e-30) / max(sig[mid].sum(), 1e-30))
            # transients: high band (> 2 kHz) energy just before and at each hit
            yh = signal.sosfiltfilt(hp, y2.mean(axis=0))
            pre, loss = [], []
            ms = rate // 1000
            for t, _ in onset_list:
                # the attack, to the millisecond: where the high band first
                # comes within 12 dB of the hit's peak
                i0 = int(t * rate) - 20 * ms
                if i0 - 30 * ms < 0 or i0 + 60 * ms > n:
                    continue
                blk = xh[i0:i0 + 40 * ms].reshape(40, ms)
                env = np.mean(blk ** 2, axis=1)
                if env.max() <= 1e-12:
                    continue
                i = i0 + int(np.flatnonzero(env >= env.max() * 10 ** (-12 / 10))[0]) * ms
                a, b, c = i - 25 * ms, i - 3 * ms, i + 20 * ms
                hit = np.mean(xh[i:c] ** 2)
                floor = hit * 10 ** (-60 / 10)        # silence, for this hit
                ex, ey = np.mean(xh[a:b] ** 2), np.mean(yh[a:b] ** 2)
                pre.append(10 * math.log10((ey + floor) / (ex + floor)))
                px, py = np.max(np.abs(xh[i:c])), np.max(np.abs(yh[i:c]))
                if px > 1e-6:
                    loss.append(20 * math.log10(max(py, 1e-12) / px))
            pre, loss = np.array(pre), np.array(loss)
            tp_y = true_peak(y2)
            i_y = loudness(y2, rate, int(round(rate * FRAME_S)), -(-n // int(round(rate * FRAME_S))))[0]
            # where the codec's spectrum falls 10 dB below the original
            cut = None
            f = 20000.0
            while f > 2000:
                m = (freqs >= f / 2 ** (1 / 12)) & (freqs < f * 2 ** (1 / 12))
                if m.any() and ltx[m].sum() > 1e-12 and lty[m].sum() / ltx[m].sum() >= 0.1:
                    cut = round(f)
                    break
                f /= 2 ** (1 / 6)
            results.append({
                "id": cid, "label": label, "available": True, "encoded_bytes": size, "delay_samples": d,
                "band_change_db": change, "band_noise_db": noise, "damage_db": _rs(score, 1),
                "cutoff_hz": cut,
                "pre_echo_db_median": _rs(np.median(pre), 1) if pre.size else None,
                "pre_echo_share": _rs(np.mean(pre >= T["pre_echo_db"]), 3) if pre.size else None,
                "transient_loss_db_median": _rs(np.median(loss), 1) if loss.size else None,
                "true_peak_dbtp": _rs(tp_y, 2) if tp_y is not None else None,
                "true_peak_overshoot_db": _rs(tp_y - tp_x, 2) if tp_y is not None and tp_x is not None else None,
                "lufs_integrated": _rs(i_y, 2) if i_y is not None else None,
            })
    return results


# ── the whole analysis ───────────────────────────────────────────────────────

def analysis_key(stems, ffmpeg_version):
    h = hashlib.sha256()
    # the engine's own source is part of the key: any change to how things
    # are measured makes old results stale
    code = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    h.update(json.dumps({"version": VERSION, "worker": WORKER_VERSION, "code": code,
                         "stems": [[s["group"], s["sha256"]] for s in stems],
                         "ffmpeg": ffmpeg_version, "thresholds": T}, sort_keys=True).encode())
    return h.hexdigest()


def analyze_project(project_dir, ffmpeg=None, progress=None, log=None, force=False):
    progress = progress or (lambda f, s=None: None)
    log = log or (lambda s: None)
    project_dir = Path(project_dir)
    proj = json.loads((project_dir / "project.json").read_text())
    stems = sorted(proj["stems"], key=lambda s: ORDER.index(s["group"]) if s["group"] in ORDER else 99)
    ff_version = _ffmpeg_version(ffmpeg) if ffmpeg else None
    key = analysis_key(stems, ff_version)
    out_path = project_dir / "analysis.json"
    if not force and out_path.exists():
        try:
            old = json.loads(out_path.read_text())
            if old.get("key") == key:
                progress(1.0, "Analysis up to date")
                return {"file": "analysis.json", "key": key, "cached": True, "log": old.get("log", [])}
        except (OSError, ValueError):
            pass

    lines = []

    def say(s):
        lines.append(s)
        log(s)

    audio = {}
    rate = None
    for s in stems:
        a, r = wavio.read_stereo(project_dir / s["file"])
        rate = rate or r
        if r != rate:
            raise ValueError(f"{s['file']} is at {r} Hz, the project at {rate} Hz")
        audio[s["group"]] = a.astype(np.float64)
    frames = max(a.shape[1] for a in audio.values())
    mix = np.zeros((2, frames))
    for a in audio.values():
        mix[:, :a.shape[1]] += a
    hop = int(round(rate * FRAME_S))
    n = max(1, -(-frames // hop))
    groups = [g for g in audio if g != "residual"]

    tracks, stats, levels, active = {}, {}, {}, {}
    work = ["mix"] + list(audio)
    for wi, g in enumerate(work):
        progress(0.05 + 0.55 * wi / len(work), f"Analysing {LABEL.get(g, g)}")
        x = mix if g == "mix" else audio[g]
        st = band_stats(x, rate, hop, n)
        level, crest, peak = level_stats(x, hop, n)
        integ, lra, short = loudness(x, rate, hop, n)
        mono = x.mean(axis=0)
        on = onsets(mono, rate)
        stats[g], levels[g] = st, level
        act = activity(level) if level.max() > T["active_floor_db"] else np.zeros(n, bool)
        if g != "mix":
            active[g] = act
        P = st["P"][:len(BANDS)]
        energy = P.sum(axis=1)
        tot = energy.sum()
        width = st["PS"][:len(BANDS)] / np.maximum(st["PM"][:len(BANDS)] + st["PS"][:len(BANDS)], 1e-30)
        corr = st["C"][:len(BANDS)] / np.sqrt(np.maximum(st["PL"][:len(BANDS)] * st["PR"][:len(BANDS)], 1e-60))
        silent = _db(P) < T["band_silent_db"]
        width[silent] = np.nan
        corr[silent] = np.nan
        crest_active = crest[act & np.isfinite(crest)]
        summary = {
            "lufs_integrated": _rs(integ, 2) if integ is not None else None,
            "lra_lu": _rs(lra, 1) if lra is not None else None,
            "peak_dbfs": _rs(20 * math.log10(peak), 2) if peak > 0 else None,
            "crest_db": _rs(20 * math.log10(peak) - 10 * math.log10(np.mean(x ** 2)), 1) if peak > 0 else None,
            "crest_median_db": _rs(np.median(crest_active), 1) if crest_active.size else None,
            "active_share": _rs(act.mean(), 3),
            "band_share": {bid: (_rs(100 * energy[k] / tot, 1) if tot > 0 else None) for k, bid in enumerate(BAND_IDS)},
            "width": {bid: (_rs(np.nanmedian(width[k]), 2) if np.isfinite(width[k]).any() else None) for k, bid in enumerate(BAND_IDS)},
            "correlation": {bid: (_rs(st["C"][k].sum() / math.sqrt(st["PL"][k].sum() * st["PR"][k].sum()), 2)
                                  if st["PL"][k].sum() * st["PR"][k].sum() > 1e-20 else None) for k, bid in enumerate(BAND_IDS)},
            "onsets": len(on),
        }
        if g == "mix":
            summary["true_peak_dbtp"] = _rs(true_peak(x), 2)
        tracks[g] = {
            "label": LABEL.get(g, g),
            "summary": summary,
            "frames": {
                "level_db": _r(level, 1),
                "lufs_short": _r(np.maximum(short, -70), 1),
                "crest_db": _r(crest, 1),
                "bands_db": {bid: _r(_db(P[k]), 1) for k, bid in enumerate(BAND_IDS)},
                "focus_db": _r(_db(st["P"][len(BANDS)]), 1),
                "width": {bid: _r(width[k], 2) for k, bid in enumerate(BAND_IDS)},
                "correlation": {bid: _r(np.clip(corr[k], -1, 1), 2) for k, bid in enumerate(BAND_IDS)},
                **({"active": [int(v) for v in act]} if g != "mix" else {}),
            },
            "onsets": on,
            "spectrum": spectrum_points(st["ltas"], st["freqs"], rate),
        }

    progress(0.62, "Kicks and transients")
    kick_list = None
    if "drums" in audio:
        kick_list = kicks(audio["drums"].mean(axis=0), rate)
        k = np.array([p for _, _, p in kick_list if p is not None])
        tracks["drums"]["kicks"] = kick_list
        tracks["drums"]["summary"]["kicks"] = len(kick_list)
        tracks["drums"]["summary"]["kick_punch_db_median"] = _rs(np.median(k), 1) if k.size else None

    progress(0.66, "Vocal pitch")
    pitch = {}
    for g in ("vocals", "backing_vocals"):
        if g in audio and active[g].any():
            pitch[g] = pitch_range(audio[g].mean(axis=0), rate, n)

    progress(0.72, "Masking and sections")
    mask = masking(stats, active, groups)
    kb = kick_bass(audio["drums"].mean(axis=0), audio["bass"].mean(axis=0), rate, kick_list) if "drums" in audio and "bass" in audio else None
    events, secs = sections(levels, levels["mix"], n)

    progress(0.76, "Translation")
    mst = stats["mix"]
    sub, bass = mst["P"][0].sum(), mst["P"][1].sum()
    translation = {
        "sub_share_of_bass": _rs(100 * sub / (sub + bass), 1) if sub + bass > 0 else None,
        "low_end_share": _rs(100 * (sub + bass) / mst["P"][:len(BANDS)].sum(), 1),
        "mono_fold": mono_fold(mst),
        "stems": {g: {"sub_share_of_bass": (_rs(100 * stats[g]["P"][0].sum() / (stats[g]["P"][0].sum() + stats[g]["P"][1].sum()), 1)
                                            if stats[g]["P"][0].sum() + stats[g]["P"][1].sum() > 1e-12 else None),
                      "mono_fold_db": mono_fold(stats[g])["overall_db"]} for g in audio},
        "mono_loss_db": _r(10 * np.log10(np.maximum(mst["PM"][:len(BANDS)].sum(axis=0), 1e-30)
                                         / np.maximum(mst["P"][:len(BANDS)].sum(axis=0), 1e-30)), 1),
    }
    codec = None
    if ffmpeg and ff_version:
        progress(0.8, "Codec round trip (AAC, Opus)")
        codec = codec_damage(ffmpeg, mix, rate, tracks["mix"]["onsets"], mst)
    translation["codec"] = codec

    doc = {
        "format": "stem-forge-analysis", "version": VERSION, "key": key, "worker": WORKER_VERSION,
        "rate": rate, "frames": frames, "duration_s": _rs(frames / rate, 3),
        "frame_s": FRAME_S, "frame_count": n,
        "bands": [{"id": b[0], "label": b[1], "lo_hz": b[2], "hi_hz": min(b[3], rate // 2)} for b in BANDS],
        "focus_band": {"id": FOCUS[0], "label": FOCUS[1], "lo_hz": FOCUS[2], "hi_hz": FOCUS[3]},
        "thresholds": T,
        "order": work,
        "tracks": tracks,
        "pitch": pitch,
        "masking": {"pairs": mask, "kick_bass": kb},
        "events": events,
        "sections": secs,
        "translation": translation,
        "ffmpeg": {"path": ffmpeg, "version": ff_version} if ff_version else None,
    }
    _summarise(doc, say)
    doc["log"] = lines
    tmp = out_path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(doc, sort_keys=True, separators=(",", ":"), ensure_ascii=False, allow_nan=False))
    os.replace(tmp, out_path)
    progress(1.0, "Analysis done")
    return {"file": "analysis.json", "key": key, "cached": False, "log": lines}


def _t(s):
    s = int(round(s))
    return f"{s // 60}:{s % 60:02d}"


def _summarise(doc, say):
    """The plain-language lines for the decision log."""
    m = doc["tracks"]["mix"]["summary"]
    say(f"Analysis: the mix is {m['lufs_integrated']} LUFS integrated, true peak {m['true_peak_dbtp']} dBTP, "
        f"loudness range {m['lra_lu']} LU.")
    tr = doc["translation"]
    if tr["sub_share_of_bass"] is not None:
        say(f"Low end: {tr['sub_share_of_bass']:.0f} % of the mix's bass energy (20–120 Hz) is sub (below 60 Hz), "
            f"which small speakers can't play.")
    b = tr["stems"].get("bass")
    if b and b["sub_share_of_bass"] is not None:
        say(f"Bass stem: {b['sub_share_of_bass']:.0f} % of its energy below 120 Hz sits below 60 Hz.")
    mf = tr["mono_fold"]
    worst = min(((v, k) for k, v in mf["bands_db"].items() if v is not None), default=None)
    if worst:
        say(f"Mono fold: {mf['overall_db']} dB overall; the most is lost in {dict((x[0], x[1]) for x in BANDS)[worst[1]].lower()} "
            f"({worst[0]} dB).")
    d = doc["tracks"].get("drums")
    if d and "kicks" in d:
        say(f"Drums: {len(d['kicks'])} kick hits; median punch {d['summary'].get('kick_punch_db_median')} dB "
            f"(hit over its tail), crest factor {d['summary'].get('crest_median_db')} dB.")
    kb = doc["masking"]["kick_bass"]
    if kb:
        say(f"Kick and bass: on {100 * kb['colliding_share']:.0f} % of kicks the bass is within 6 dB of the kick in "
            f"{T['kick_band_hz'][0]}–{T['kick_band_hz'][1]} Hz (median {kb['bass_to_kick_db_median']} dB).")
    for g, p in doc["pitch"].items():
        if p.get("lowest_sustained_hz") and not p.get("reliable"):
            say(f"{LABEL[g]}: pitch range not reliable (voiced only {100 * p['voiced_share']:.0f} % of the time, "
                f"or chords); not used.")
        elif p.get("lowest_sustained_hz"):
            say(f"{LABEL[g]}: lowest sustained note {p['lowest_note']} ({p['lowest_sustained_hz']:.0f} Hz), "
                f"highest {p['highest_note']} ({p['highest_sustained_hz']:.0f} Hz).")
    secs = doc["sections"]
    if secs:
        say("Sections: " + "; ".join(f"{s['title']} {_t(s['start'])}–{_t(s['end'])}" for s in secs) + ".")
    names = {b[0]: b[1].lower() for b in BANDS}
    names[FOCUS[0]] = FOCUS[1]
    found = {(p["a"], p["b"]): p["bands"] for p in doc["masking"]["pairs"]}
    said = set()
    # the collisions the auto-mix acts on first, then the worst of the rest
    for a, b, bands in MASK_CHECKS:
        got = found.get((a, b)) or found.get((b, a)) or {}
        for bid in bands:
            if a in doc["tracks"] and b in doc["tracks"]:
                v = got.get(bid)
                said.add((a, b, bid))
                say(f"Masking: {LABEL[a]} and {LABEL[b]} " + (
                    f"collide in {names[bid]} for {100 * v['share']:.0f} % of the time that band is audible "
                    f"(strength {v['strength']}, 1 = equally loud)." if v else f"don't collide in {names[bid]}."))
    rest = sorted(((v["share"] * v["strength"], p["a"], p["b"], bid, v["share"]) for p in doc["masking"]["pairs"]
                   for bid, v in p["bands"].items() if (p["a"], p["b"], bid) not in said and (p["b"], p["a"], bid) not in said),
                  reverse=True)
    for _, a, b, bid, share in rest[:2]:
        say(f"Masking: {LABEL[a]} and {LABEL[b]} also collide in {names[bid]} for {100 * share:.0f} % of the time.")
    for c in doc["translation"]["codec"] or []:
        if not c["available"]:
            say(f"{c['label']}: not measured ({c['reason']}).")
            continue
        say(f"{c['label']}: codec noise {c['damage_db']} dB below the music in 400 Hz–12 kHz; air "
            f"{c['band_change_db']['air']} dB; pre-echo on {100 * (c['pre_echo_share'] or 0):.0f} % of hits; "
            f"true peak after encoding {c['true_peak_dbtp']} dBTP.")
    if doc["translation"]["codec"] is None:
        say("Codec damage: not measured (no ffmpeg found; see Components → Tools).")
