"""Find a single extra span in a stem export before building the residual."""
import numpy as np


def extra_span(stems, original, rate):
    """Return (start, length) in source samples, or None without clear anchors."""
    frames = original.shape[1]
    gap = stems.shape[1] - frames
    if not rate * 0.02 <= gap <= rate * 2 or frames < rate * 10:
        return None

    from scipy.signal import butter, resample_poly, sosfiltfilt

    factor = max(1, rate // 6000)
    probe_rate = rate / factor
    filt = butter(3, [150, min(2400, probe_rate * 0.4)], "bandpass", fs=probe_rate, output="sos")

    def probe(audio):
        mono = audio.mean(axis=0)
        return sosfiltfilt(filt, resample_poly(mono, 1, factor))

    master = probe(original)
    before = probe(stems[:, :frames])
    after = probe(stems[:, gap:])
    window = int(2 * probe_rate)
    stride = max(window // 2, master.size // 120)

    def correlation(a, b):
        energy = np.linalg.norm(a) * np.linalg.norm(b)
        return float(np.dot(a, b) / energy) if energy > 0 else 0

    anchors = []
    for start in range(0, master.size - window + 1, stride):
        stop = start + window
        x = master[start:stop]
        if np.linalg.norm(x) / np.sqrt(window) < 0.001:
            continue
        left, right = correlation(x, before[start:stop]), correlation(x, after[start:stop])
        if max(left, right) >= 0.65 and abs(left - right) >= 0.18:
            anchors.append((start, right > left))

    # A trimmed tail has only unshifted anchors. A constant offset, repeated
    # edit or unrelated master cannot supply this before/after pattern.
    before_anchors = [start for start, shifted in anchors if not shifted]
    after_anchors = [start for start, shifted in anchors if shifted]
    if min(len(before_anchors), len(after_anchors)) < 2 or before_anchors[-1] >= after_anchors[0]:
        return None
    lo, hi = before_anchors[-1], after_anchors[0] + window
    if hi - lo > probe_rate * 10:
        return None

    # Choose the splice where the switch between the two sample offsets
    # best explains the master. Fit a gain on each side so mastering level
    # differences don't dominate the timing estimate.
    def error(probed, anchor):
        start = slice(anchor, anchor + window)
        source = probed[start]
        gain = np.dot(source, master[start]) / np.dot(source, source)
        return (master[lo:hi] - probed[lo:hi] * gain) ** 2

    cost = np.cumsum(error(before, lo) - error(after, after_anchors[0]))
    cut = (lo + int(np.argmin(cost)) + 1) * factor
    return cut, gap


def remove_span(audio, start, frames, length, rate):
    """Apply one shared edit with a short crossfade; don't stretch the audio."""
    result = np.zeros((2, length), dtype=np.float32)
    stop = min(start, audio.shape[1])
    result[:, :stop] = audio[:, :stop]
    tail = audio[:, start + frames:start + frames + length - start]
    result[:, start:start + tail.shape[1]] = tail
    half = min(int(rate * 0.0025), start, length - start, audio.shape[1] - start - frames)
    if half > 0:
        region = slice(start - half, start + half)
        weight = np.linspace(0, 1, 2 * half, dtype=np.float32)
        result[:, region] = (1 - weight) * audio[:, region] + weight * audio[:, start + frames - half:start + frames + half]
    return result
