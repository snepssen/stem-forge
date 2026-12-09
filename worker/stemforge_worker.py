#!/usr/bin/env python3
# Stem Forge worker — MIT licence.
#
# A separate process that speaks one JSON object per line on stdin/stdout.
# Phase 0 carries only the protocol and one real measurement; separation
# (audio-separator / ONNX Runtime) and analysis land here in Phases 1–2.
#
#   -> {"id": 1, "method": "hello", "params": {}}
#   <- {"id": 1, "result": {...}}
#   <- {"id": 2, "event": "progress", "fraction": 0.5}
#   <- {"id": 2, "error": {"message": "..."}}
#
# stdout carries protocol lines only. Anything human goes to stderr.
# This file makes no network calls and imports nothing that does.

import array
import json
import math
import platform
import sys
import wave

VERSION = "0.0.1"


def send(obj):
    sys.stdout.write(json.dumps(obj, sort_keys=True, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def hello(_params, _progress):
    return {
        "worker": "stemforge-worker",
        "version": VERSION,
        "python": platform.python_version(),
        "platform": f"{platform.system()} {platform.machine()}",
        "methods": sorted(METHODS),
    }


def read_wav(path):
    """Planar float lists for a 16/24-bit PCM WAV (stdlib only, for Phase 0)."""
    with wave.open(path, "rb") as w:
        channels, width, rate, frames = w.getnchannels(), w.getsampwidth(), w.getframerate(), w.getnframes()
        raw = w.readframes(frames)
    if width == 3:
        # Widen each 3-byte sample to 4 bytes (value << 8) so array() can read it.
        wide = bytearray(len(raw) // 3 * 4)
        wide[1::4], wide[2::4], wide[3::4] = raw[0::3], raw[1::3], raw[2::3]
        ints, scale = array.array("i", bytes(wide)), 2147483648.0
    elif width == 2:
        ints, scale = array.array("h", raw), 32768.0
    else:
        raise ValueError(f"{width * 8}-bit PCM is not handled in Phase 0")
    if sys.byteorder != "little":
        ints.byteswap()
    return [[v / scale for v in ints[c::channels]] for c in range(channels)], rate


def analyze_wav(params, progress):
    chans, rate = read_wav(params["path"])
    out = []
    for i, ch in enumerate(chans):
        peak = max((abs(v) for v in ch), default=0.0)
        rms = math.sqrt(sum(v * v for v in ch) / max(len(ch), 1))
        out.append({
            "peak_dbfs": 20 * math.log10(peak) if peak > 0 else None,
            "rms_dbfs": 20 * math.log10(rms) if rms > 0 else None,
        })
        progress((i + 1) / len(chans))
    return {"sample_rate": rate, "frames": len(chans[0]) if chans else 0, "channels": out}


METHODS = {"hello": hello, "analyze_wav": analyze_wav}


def main():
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
            result = method(msg.get("params") or {},
                            lambda f, rid=rid: send({"id": rid, "event": "progress", "fraction": f}))
            send({"id": rid, "result": result})
        except Exception as exc:  # report every failure on the protocol, keep serving
            print(f"stemforge-worker: {type(exc).__name__}: {exc}", file=sys.stderr)
            send({"id": rid, "error": {"message": f"{type(exc).__name__}: {exc}"}})


if __name__ == "__main__":
    main()
