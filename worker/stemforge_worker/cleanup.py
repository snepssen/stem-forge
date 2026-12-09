# Stem Forge worker — MIT licence.
#
# Stem cleanup, for both input modes:
#   1. name each raw stem's canonical group (Vocals, Backing Vocals, Drums,
#      Bass, Melodic/Other), by name first and by content when the name says
#      nothing;
#   2. drop stems that are empty for nearly the whole track;
#   3. find bleed: a stem that correlates strongly with another, or whose
#      content sits almost entirely in one band where another stem carries the
#      same signal, is merged into that stem's group;
#   4. sum each group, then residual = original − Σ groups, so that with every
#      processor bypassed the groups plus the residual give back the original.
# Every decision is written as a plain-language line for the UI's log.
import re
from pathlib import Path

import numpy as np

from . import wavio

GROUPS = ["vocals", "backing_vocals", "drums", "bass", "melodic"]
GROUP_LABEL = {"vocals": "Vocals", "backing_vocals": "Backing Vocals", "drums": "Drums", "bass": "Bass",
               "melodic": "Melodic/Other", "residual": "Residual"}
BANDS = [("sub", 20, 60), ("bass", 60, 120), ("low-mid", 120, 400), ("mid", 400, 2000),
         ("presence", 2000, 6000), ("brilliance", 6000, 12000), ("air", 12000, 24000)]

NAME_RULES = [
    (r"backing|harmon|choir|chorus|bgv|double|instrumental vocals", "backing_vocals"),
    (r"vocal|vox|voice|lead|acapella|a cappella|sing", "vocals"),
    (r"drum|percussion|perc|kick|snare|hat|cymbal", "drums"),
    (r"bass|808|sub", "bass"),
    (r"guitar|key|piano|synth|string|brass|woodwind|horn|organ|pad|other|fx|sfx|ambien|instrument", "melodic"),
]

# Thresholds, in one place so the log can quote them and Phase 2 can tune them.
EMPTY_DBFS = -55.0          # a 100 ms frame quieter than this is silent
EMPTY_ACTIVE_SHARE = 0.01   # empty if active in less than 1 % of the track
BLEED_CORR = 0.5            # full-band correlation that counts as the same signal
BAND_SHARE = 0.85           # "almost entirely inside one band"
BAND_CORR = 0.5             # band-limited correlation for containment bleed


def group_from_name(name):
    n = name.lower().replace("_", " ")
    for pattern, group in NAME_RULES:
        if re.search(pattern, n):
            return group
    return None


def _frames_rms_db(mono, rate, frame_s=0.1):
    hop = int(rate * frame_s)
    k = len(mono) // hop
    if k == 0:
        return np.array([-200.0])
    f = mono[: k * hop].astype(np.float64).reshape(k, hop)
    return 10 * np.log10(np.mean(f * f, axis=1) + 1e-20)


def _spectra(mono, rate, nfft=8192):
    """Non-overlapping rectangular frames: Parseval holds exactly, so sums of
    |X|² and Re(X·conj Y) over bins are energies and inner products."""
    k = max(1, len(mono) // nfft)
    f = np.zeros((k, nfft), np.float32)
    seg = mono[: k * nfft]
    f.reshape(-1)[: len(seg)] = seg
    return np.fft.rfft(f, axis=1).astype(np.complex64)


def _band_masks(rate, nfft):
    freqs = np.fft.rfftfreq(nfft, 1.0 / rate)
    return [(name, (freqs >= lo) & (freqs < hi)) for name, lo, hi in BANDS]


def measure(stems, rate):
    """Per-stem facts the decisions are made from (also shown in the UI)."""
    masks = _band_masks(rate, 8192)
    facts, spectra = {}, {}
    for name, a in stems.items():
        mono = (a[0].astype(np.float64) + a[1]) * 0.5
        frames = _frames_rms_db(mono, rate)
        X = _spectra(mono.astype(np.float32), rate)
        power = np.abs(X) ** 2
        band_e = np.array([power[:, m].sum() for _, m in masks], dtype=np.float64)
        total = band_e.sum()
        energy_db = 10 * np.log10(np.mean(mono * mono) + 1e-20)
        facts[name] = {
            "energy_dbfs": round(float(energy_db), 2),
            "peak_dbfs": round(float(20 * np.log10(np.abs(a).max() + 1e-12)), 2),
            "active_share": round(float(np.mean(frames > EMPTY_DBFS)), 4),
            "band_share": {b: round(float(e / total), 4) if total > 0 else 0.0 for (b, _), e in zip(masks, band_e)},
            "_band_energy": band_e,
            "_total": float(total),
        }
        spectra[name] = X
    return facts, spectra, masks


def _corr(X, Y, mask=None):
    if mask is not None:
        X, Y = X[:, mask], Y[:, mask]
    xy = np.sum((X * np.conj(Y)).real, dtype=np.float64)
    xx = np.sum(np.abs(X) ** 2, dtype=np.float64)
    yy = np.sum(np.abs(Y) ** 2, dtype=np.float64)
    if xx <= 0 or yy <= 0:
        return 0.0
    return float(xy / np.sqrt(xx * yy))


def clean(raw, rate, original, project_dir, log, progress=None):
    """raw: {name: (2, n) float32}. original: (2, n) float32 or None (then the
    original is the sum of every raw stem). Writes <project>/stems/*.wav."""
    n = next(iter(raw.values())).shape[1]
    given_original = original is not None
    if original is None:
        acc = np.zeros((2, n), np.float64)
        for a in raw.values():
            acc += a
        original = acc.astype(np.float32)
    facts, spectra, masks = measure(raw, rate)
    if progress:
        progress(0.4)

    # 1. Groups by name, then by content.
    group = {}
    for name in raw:
        g = group_from_name(name)
        how = "by name"
        if g is None:
            share = facts[name]["band_share"]
            low = share["sub"] + share["bass"]
            g = "bass" if low > 0.6 else "melodic"
            how = f"by content ({low * 100:.0f} % of its energy below 120 Hz)"
        group[name] = g
        log(f"{name}: {GROUP_LABEL[g]} ({how}); {facts[name]['energy_dbfs']:.1f} dBFS average, "
            f"active {facts[name]['active_share'] * 100:.1f} % of the track.")

    # 2. Empty stems.
    kept = []
    for name in raw:
        if facts[name]["active_share"] < EMPTY_ACTIVE_SHARE:
            log(f"{name}: active in only {facts[name]['active_share'] * 100:.2f} % of the track "
                f"(below {EMPTY_DBFS:.0f} dBFS elsewhere) → dropped; whatever it holds stays in Residual.")
            facts[name]["decision"] = "dropped: empty"
        else:
            kept.append(name)

    # 3. Bleed. Pairs are checked quietest-first, so a quiet copy is merged
    #    into the louder original rather than the other way round.
    merged_into = {}
    order = sorted(kept, key=lambda s: facts[s]["_total"])
    for i, a in enumerate(order):
        best = None
        for b in order[i + 1:]:
            if b in merged_into:
                continue
            c = _corr(spectra[a], spectra[b])
            if c >= BLEED_CORR and (best is None or c > best[1]):
                best = (b, c, "full band", None)
            fa = facts[a]
            dom = max(fa["band_share"], key=fa["band_share"].get)
            if fa["band_share"][dom] >= BAND_SHARE:
                bi = [bn for bn, _ in masks].index(dom)
                if facts[b]["_band_energy"][bi] >= fa["_band_energy"][bi]:
                    cb = _corr(spectra[a], spectra[b], masks[bi][1])
                    if cb >= BAND_CORR and (best is None or cb > best[1]):
                        best = (b, cb, "band", dom)
        if best:
            b, c, kind, band = best
            target = b
            while target in merged_into:
                target = merged_into[target]
            merged_into[a] = target
            if kind == "full band":
                why = f"correlates {c:.2f} with {b} (≥ {BLEED_CORR})"
            else:
                why = (f"{facts[a]['band_share'][band] * 100:.0f} % of its energy is in the {band} band, "
                       f"where it correlates {c:.2f} with {b}")
            log(f"{a}: {why} → bleed, merged into {GROUP_LABEL[group[target]]} with {target}.")
            facts[a]["decision"] = f"merged into {target} ({kind} bleed, r = {c:.2f})"
    if progress:
        progress(0.7)

    # 4. Sum groups, write, compute the residual.
    members = {g: [] for g in GROUPS}
    for name in kept:
        target = merged_into.get(name, name)
        members[group[target]].append(name)
        facts[name].setdefault("decision", f"kept in {GROUP_LABEL[group[target]]}")
    out_dir = Path(project_dir) / "stems"
    out_dir.mkdir(parents=True, exist_ok=True)
    for old in out_dir.glob("*.wav"):
        old.unlink()
    total = np.zeros((2, n), np.float64)
    written = []
    for g in GROUPS:
        if not members[g]:
            continue
        acc = np.zeros((2, n), np.float64)
        for name in members[g]:
            acc += raw[name]
        stem = acc.astype(np.float32)
        total += stem
        written.append((g, stem, members[g]))
    residual = (original.astype(np.float64) - total).astype(np.float32)
    written.append(("residual", residual, [s for s in raw if s not in kept]))

    # The null test needs the original. When none was given (mode B, stems
    # only), the implied original is the sum of every raw stem: save it.
    reference = None
    if not given_original:
        reference = "reference.wav"
        wavio.write_float(Path(project_dir) / reference, original, rate)

    stems_out = []
    for g, stem, mem in written:
        f = out_dir / f"{g}.wav"
        wavio.write_float(f, stem, rate)
        stems_out.append({"group": g, "label": GROUP_LABEL[g], "file": f"stems/{f.name}", "members": mem,
                          "sha256": wavio.sha256_file(f),
                          "energy_dbfs": round(float(10 * np.log10(np.mean(stem.astype(np.float64) ** 2) + 1e-20)), 2)})
    if given_original:
        # How well do the stems explain the given mix? Suno renders its stems
        # separately from its master, so they rarely sum to it exactly.
        mo = original.astype(np.float64).mean(0)
        so = np.zeros(n, np.float64)
        for name in raw:
            so += raw[name].mean(0)
        den = np.sqrt(np.dot(mo, mo) * np.dot(so, so))
        c = float(np.dot(mo, so) / den) if den > 0 else 0.0
        g = float(np.dot(mo, so) / np.dot(so, so)) if np.dot(so, so) > 0 else 0.0
        log(f"All stems together correlate {c:.3f} with the given original (best-fit gain "
            f"{20 * np.log10(abs(g) + 1e-12):+.1f} dB)."
            + (" They were rendered separately from that master; the residual carries the difference. "
               "Leave the original out to work from the stems alone." if c < 0.99 else ""))
    orig_e = np.mean(original.astype(np.float64) ** 2)
    res_e = np.mean(residual.astype(np.float64) ** 2)
    rel = 10 * np.log10(res_e / orig_e) if orig_e > 0 and res_e > 0 else -200.0
    log(f"Residual (original − kept stems): {rel:.1f} dB relative to the original"
        + (" — the stems account for almost all of it." if rel < -40 else
           " — a real part of the song lives only here; it plays with everything else." if rel > -20 else "."))

    # The same null the app runs through the DSP core, here in float64.
    recon = total + residual.astype(np.float64)
    err = np.abs(recon - original.astype(np.float64)).max()
    null_db = 20 * np.log10(err) if err > 0 else None
    for f in facts.values():
        f.pop("_band_energy", None)
        f.pop("_total", None)
    if progress:
        progress(1.0)
    return {"rate": rate, "frames": n, "stems": stems_out, "raw": facts, "reference": reference,
            "residual_relative_db": round(float(rel), 2), "worker_null_peak_dbfs": null_db,
            "thresholds": {"empty_dbfs": EMPTY_DBFS, "empty_active_share": EMPTY_ACTIVE_SHARE,
                           "bleed_corr": BLEED_CORR, "band_share": BAND_SHARE, "band_corr": BAND_CORR}}
