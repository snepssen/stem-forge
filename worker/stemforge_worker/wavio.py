# Stem Forge worker — MIT licence.
# WAV in and out with numpy only (no libsndfile, which is LGPL). Reads
# 16/24/32-bit PCM and 32/64-bit float, plain or WAVE_FORMAT_EXTENSIBLE.
# Always returns float32, shape (channels, frames).
import hashlib
import struct

import numpy as np


class WavError(Exception):
    pass


def read(path):
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < 12 or data[0:4] != b"RIFF" or data[8:12] != b"WAVE":
        raise WavError(f"{path} is not a RIFF/WAVE file")
    pos, fmt, payload = 12, None, None
    while pos + 8 <= len(data):
        cid, size = data[pos:pos + 4], struct.unpack_from("<I", data, pos + 4)[0]
        body = pos + 8
        if cid == b"fmt ":
            tag, ch, rate, _, _, bits = struct.unpack_from("<HHIIHH", data, body)
            if tag == 0xFFFE and size >= 40:
                tag = struct.unpack_from("<H", data, body + 24)[0]
            fmt = (tag, ch, rate, bits)
        elif cid == b"data":
            payload = data[body:body + size]
            if body + size > len(data):
                raise WavError(f"{path} ends early")
        pos = body + size + (size & 1)
    if fmt is None or payload is None:
        raise WavError(f"{path}: no fmt or data chunk")
    tag, ch, rate, bits = fmt
    width = bits // 8
    frames = len(payload) // (width * ch)
    payload = payload[: frames * width * ch]
    if tag == 1 and bits == 16:
        x = np.frombuffer(payload, "<i2").astype(np.float32) / 32768.0
    elif tag == 1 and bits == 24:
        b = np.frombuffer(payload, np.uint8).reshape(-1, 3).astype(np.int32)
        v = b[:, 0] | (b[:, 1] << 8) | (b[:, 2] << 16)
        v = np.where(v >= 1 << 23, v - (1 << 24), v)
        x = (v.astype(np.float64) / 8388608.0).astype(np.float32)
    elif tag == 1 and bits == 32:
        x = (np.frombuffer(payload, "<i4").astype(np.float64) / 2147483648.0).astype(np.float32)
    elif tag == 3 and bits == 32:
        x = np.frombuffer(payload, "<f4").astype(np.float32)
    elif tag == 3 and bits == 64:
        x = np.frombuffer(payload, "<f8").astype(np.float32)
    else:
        raise WavError(f"{path}: unsupported format tag {tag}, {bits} bit")
    return np.ascontiguousarray(x.reshape(frames, ch).T), rate


def read_stereo(path):
    """(2, frames) float32: mono is duplicated, extra channels are dropped."""
    x, rate = read(path)
    if x.shape[0] == 1:
        x = np.repeat(x, 2, axis=0)
    return np.ascontiguousarray(x[:2]), rate


def write_float(path, audio, rate):
    """32-bit float WAV, bit-exact for float32 input. audio: (channels, frames)."""
    a = np.ascontiguousarray(np.asarray(audio, dtype=np.float32).T)
    ch = a.shape[1]
    payload = a.astype("<f4").tobytes()
    header = b"RIFF" + struct.pack("<I", 36 + len(payload)) + b"WAVE"
    header += b"fmt " + struct.pack("<IHHIIHH", 16, 3, ch, rate, rate * ch * 4, ch * 4, 32)
    header += b"data" + struct.pack("<I", len(payload))
    with open(path, "wb") as f:
        f.write(header)
        f.write(payload)


def sha256_file(path, chunk=1 << 22):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(chunk)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def sha256_audio(audio, rate):
    """Hash of the decoded samples and rate, so a re-saved file with the same
    audio (different metadata chunks) still hits the separation cache."""
    h = hashlib.sha256()
    h.update(struct.pack("<II", rate, audio.shape[0]))
    h.update(np.ascontiguousarray(audio, dtype="<f4").tobytes())
    return h.hexdigest()
