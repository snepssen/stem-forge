# Stem Forge worker — MIT licence.
#
# Inference around the vendored architectures (arch/, MIT). Everything that
# decides the output lives here and is deterministic: no random shifts, fixed
# chunking, fixed windows, eval mode, no autocast. Input and output are
# float32 numpy arrays at the model's own rate (44.1 kHz), shape (2, frames).
import fractions
import math

import numpy as np
import torch
import yaml

from . import registry

MODEL_RATE = 44100


# --- Config loading: YAML with the one non-standard tag UVR configs use -------

class _ConfigLoader(yaml.SafeLoader):
    pass


_ConfigLoader.add_constructor("tag:yaml.org,2002:python/tuple",
                              lambda loader, node: tuple(loader.construct_sequence(node)))


class Config(dict):
    """dict with attribute access, which TFC_TDF_net expects."""

    def __getattr__(self, key):
        try:
            v = self[key]
        except KeyError as e:
            raise AttributeError(key) from e
        return Config(v) if isinstance(v, dict) else v


def load_config(path):
    with open(path) as f:
        return Config(yaml.load(f, Loader=_ConfigLoader))


def pick_device(requested="auto"):
    if requested == "cpu":
        return torch.device("cpu")
    if requested in ("auto", "mps") and torch.backends.mps.is_available():
        return torch.device("mps")
    if requested in ("auto", "cuda") and torch.cuda.is_available():
        return torch.device("cuda")
    return torch.device("cpu")


def _set_deterministic(device):
    torch.manual_seed(0)
    torch.use_deterministic_algorithms(True, warn_only=True)
    if device.type == "cpu":
        # Same thread count every run: a CPU reduction is only reproducible
        # when it is split the same way.
        torch.set_num_threads(max(1, min(8, torch.get_num_threads())))


# --- Chunked overlap-add for the spectrogram models (RoFormer, MDX23C) ---------

def _demix_chunks(model, mix, chunk, overlap, device, progress, out_stems):
    """MSST-style demix: chunks of `chunk` frames, hop chunk//overlap, linear
    fades of chunk//10 at the inner edges, reflect padding at the borders."""
    mix_t = torch.from_numpy(mix)
    step = chunk // overlap
    fade = chunk // 10
    border = chunk - step
    length0 = mix_t.shape[-1]
    padded = length0 > 2 * border and border > 0
    if padded:
        mix_t = torch.nn.functional.pad(mix_t[None], (border, border), mode="reflect")[0]
    total = mix_t.shape[-1]
    window = torch.ones(chunk)
    window[:fade] = torch.linspace(0, 1, fade)
    window[-fade:] = torch.linspace(1, 0, fade)
    result = torch.zeros((out_stems, 2, total), dtype=torch.float64)
    counter = torch.zeros((total,), dtype=torch.float64)
    starts = list(range(0, total, step))
    with torch.inference_mode():
        for n, i in enumerate(starts):
            part = mix_t[:, i:i + chunk]
            length = part.shape[-1]
            if length < chunk:
                mode = "reflect" if length > chunk // 2 + 1 else "constant"
                part = torch.nn.functional.pad(part[None], (0, chunk - length), mode=mode)[0]
            y = model(part[None].to(device)).to("cpu").to(torch.float64)
            y = y.reshape(out_stems, 2, chunk)
            w = window.clone()
            if i == 0:
                w[:fade] = 1
            if i + chunk >= total:
                w[-fade:] = 1
            w = w.to(torch.float64)
            result[..., i:i + length] += y[..., :length] * w[:length]
            counter[i:i + length] += w[:length]
            if progress:
                progress((n + 1) / len(starts))
    est = result / counter
    if padded:
        est = est[..., border:border + length0]
    return est.to(torch.float32).numpy()


class RoformerSeparator:
    def __init__(self, models_dir, model, device, overlap=None):
        cfg = load_config(registry.path_of(models_dir, model, "config"))
        weights = registry.path_of(models_dir, model, "weights")
        if model["arch"] == "bs_roformer":
            from .arch.roformer.bs_roformer import BSRoformer as Net
        else:
            from .arch.roformer.mel_band_roformer import MelBandRoformer as Net
        self.net = Net(**dict(cfg["model"]))
        state = torch.load(weights, map_location="cpu", weights_only=True)
        self.net.load_state_dict(state.get("state_dict", state) if isinstance(state, dict) else state)
        self.net.eval().to(device)
        self.device = device
        self.chunk = int(cfg["audio"]["chunk_size"])
        self.overlap = int(overlap or cfg.get("inference", {}).get("num_overlap", 2))
        self.instruments = list(cfg["training"]["instruments"])
        self.target = cfg["training"].get("target_instrument")

    def __call__(self, mix, progress=None):
        est = _demix_chunks(self.net, mix, self.chunk, self.overlap, self.device, progress, 1)
        return {"vocals": est[0]}


class MDX23CSeparator:
    def __init__(self, models_dir, model, device, overlap=None):
        from .arch.tfc_tdf_v3 import TFC_TDF_net
        cfg = load_config(registry.path_of(models_dir, model, "config"))
        weights = registry.path_of(models_dir, model, "weights")
        self.net = TFC_TDF_net(cfg, device)
        state = torch.load(weights, map_location="cpu", weights_only=True)
        self.net.load_state_dict(state.get("state_dict", state))
        self.net.eval().to(device)
        self.device = device
        self.chunk = int(cfg.audio.chunk_size)
        self.overlap = int(overlap or cfg.get("inference", {}).get("num_overlap", 2))
        self.instruments = list(cfg.training.instruments)

    def __call__(self, mix, progress=None):
        est = _demix_chunks(self.net, mix, self.chunk, self.overlap, self.device, progress, len(self.instruments))
        out = dict(zip([s.lower() for s in self.instruments], est))
        return {"vocals": out["vocals"]}


# --- HT-Demucs ---------------------------------------------------------------

def _load_htdemucs(path):
    """weights_only loading: the pickle may name only these globals, and the
    class is mapped onto the vendored implementation. A model file that asks
    for anything else is refused instead of executed."""
    from .arch.demucs.htdemucs import HTDemucs
    safe = [
        (HTDemucs, "demucs.htdemucs.HTDemucs"),
        fractions.Fraction,
        np.dtype,
    ]
    try:
        from numpy.core.multiarray import scalar as _np_scalar  # noqa: F401  (numpy<2 name)
    except Exception:  # numpy 2 moved it
        from numpy._core.multiarray import scalar as _np_scalar
    safe.append((_np_scalar, "numpy.core.multiarray.scalar"))
    import codecs
    safe.append((codecs.encode, "_codecs.encode"))
    for dt in (np.dtypes.Float64DType, np.dtypes.Float32DType, np.dtypes.Int64DType):
        safe.append(dt)
    with torch.serialization.safe_globals(safe):
        pkg = torch.load(path, map_location="cpu", weights_only=True)
    model = HTDemucs(*pkg["args"], **pkg["kwargs"])
    model.load_state_dict(pkg["state"])
    return model


class HTDemucsSeparator:
    def __init__(self, models_dir, model, device, overlap=0.25):
        self.net = _load_htdemucs(registry.path_of(models_dir, model, "weights"))
        self.net.eval().to(device)
        self.device = device
        self.sources = list(self.net.sources)
        self.segment = int(float(self.net.segment) * self.net.samplerate)
        self.overlap = float(overlap)

    def __call__(self, mix, progress=None):
        # Normalise as demucs.separate does, then undo it on the way out.
        x = torch.from_numpy(mix).to(torch.float64)
        ref = x.mean(0)
        mean, std = ref.mean(), ref.std()
        x = ((x - mean) / (std + 1e-8)).to(torch.float32)
        length = x.shape[-1]
        seg = self.segment
        stride = int((1 - self.overlap) * seg)
        # Triangular cross-fade weights (demucs.apply, transition_power = 1).
        half = seg // 2
        weight = torch.cat([torch.arange(1, half + 1), torch.arange(seg - half, 0, -1)]).to(torch.float64)
        weight = weight / weight.max()
        out = torch.zeros((len(self.sources), 2, length), dtype=torch.float64)
        sum_w = torch.zeros(length, dtype=torch.float64)
        starts = list(range(0, length, stride))
        with torch.inference_mode():
            for n, s in enumerate(starts):
                chunk = x[:, s:s + seg]
                n_real = chunk.shape[-1]
                if n_real < seg:
                    chunk = torch.nn.functional.pad(chunk, (0, seg - n_real))
                y = self.net(chunk[None].to(self.device))[0].to("cpu").to(torch.float64)
                out[..., s:s + n_real] += y[..., :n_real] * weight[:n_real]
                sum_w[s:s + n_real] += weight[:n_real]
                if progress:
                    progress((n + 1) / len(starts))
        out = out / sum_w
        out = out * std + mean
        return {name: out[i].to(torch.float32).numpy() for i, name in enumerate(self.sources)}


def build(models_dir, model, device, overlap=None):
    arch = model["arch"]
    if arch in ("bs_roformer", "mel_band_roformer"):
        return RoformerSeparator(models_dir, model, device, overlap)
    if arch == "mdx23c":
        return MDX23CSeparator(models_dir, model, device, overlap)
    if arch == "htdemucs":
        return HTDemucsSeparator(models_dir, model, device, 0.25 if overlap is None else overlap)
    raise ValueError(f"unsupported architecture {arch}")
