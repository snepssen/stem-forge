# Stem Forge worker — MIT licence.
# The model registry (models.json) and the local model store. A model is
# "installed" when every one of its files sits in <models_dir>/<id>/ with the
# pinned size and SHA-256. Hashing 600 MB takes a couple of seconds, so a
# verified file leaves a stamp (size + mtime + hash) and is re-hashed only if
# those change.
import json
import os
import shutil
from pathlib import Path

from . import wavio

REGISTRY_PATH = Path(__file__).with_name("models.json")
BENCHMARKS_PATH = Path(__file__).with_name("benchmarks.json")


def load_registry():
    with open(REGISTRY_PATH) as f:
        return json.load(f)["models"]


def license_classes():
    with open(REGISTRY_PATH) as f:
        return json.load(f).get("license_classes", {})


def benchmarks():
    """Measurements written by scripts/bench-models.py: every installed model
    on the same Suno material, so they can be compared with each other."""
    if not BENCHMARKS_PATH.is_file():
        return {"models": {}}
    with open(BENCHMARKS_PATH) as f:
        return json.load(f)


def model_by_id(model_id):
    for m in load_registry():
        if m["id"] == model_id:
            return m
    raise KeyError(f"unknown model {model_id!r}")


def default_model(pass_name):
    for m in load_registry():
        if m["pass"] == pass_name and m.get("default"):
            return m
    raise KeyError(f"no default model for pass {pass_name!r}")


def model_dir(models_dir, model):
    return Path(models_dir) / model["id"]


def _stamp_path(path):
    return path.with_name(path.name + ".verified")


def verify_file(path, spec, force=False):
    """True if `path` is the pinned file. Uses the stamp unless forced."""
    path = Path(path)
    if not path.is_file():
        return False
    st = path.stat()
    if st.st_size != spec["size"]:
        return False
    stamp = _stamp_path(path)
    key = {"size": st.st_size, "mtime_ns": st.st_mtime_ns, "sha256": spec["sha256"]}
    if not force and stamp.is_file():
        try:
            if json.loads(stamp.read_text()) == key:
                return True
        except ValueError:
            pass
    if wavio.sha256_file(path) != spec["sha256"]:
        return False
    stamp.write_text(json.dumps(key))
    return True


def status(models_dir, model, measured=None):
    d = model_dir(models_dir, model)
    files = []
    for spec in model["files"]:
        p = d / spec["name"]
        files.append({"name": spec["name"], "present": p.is_file(), "verified": verify_file(p, spec)})
    return {
        "id": model["id"], "name": model["name"], "pass": model["pass"], "arch": model["arch"],
        "default": bool(model.get("default")), "stems": model["stems"],
        "summary": model.get("summary", ""), "maker": model.get("maker", ""),
        "license": model["license"], "license_note": model["license_note"],
        "license_class": model.get("license_class", "no-licence"),
        "openness": model.get("openness", ""), "openness_note": model.get("openness_note", ""),
        "uvr_names": model.get("uvr_names", []),
        "measured": (measured if measured is not None else benchmarks()["models"]).get(model["id"]),
        "installed": all(f["verified"] for f in files),
        "download_bytes": sum(s["size"] for s in model["files"]),
        "urls": [s["url"] for s in model["files"]],
        "files": files,
    }


def path_of(models_dir, model, role):
    for spec in model["files"]:
        if spec["role"] == role:
            p = model_dir(models_dir, model) / spec["name"]
            if not verify_file(p, spec):
                raise FileNotFoundError(
                    f"{model['name']} is not installed ({spec['name']} missing or does not match its checksum)")
            return p
    raise KeyError(f"{model['id']} has no {role} file")


# --- Importing from an existing UVR5 install (or any folder) -----------------

def uvr_search_roots():
    home = Path.home()
    roots = [
        Path("/Applications/Ultimate Vocal Remover.app/Contents/Resources/models"),
        home / "Applications/Ultimate Vocal Remover.app/Contents/Resources/models",
        home / "ultimatevocalremovergui/models",
        home / "Ultimate Vocal Remover/models",
        home / ".local/share/ultimatevocalremovergui/models",
        home / ".cache/audio-separator-models",
        Path("/tmp/audio-separator-models"),
    ]
    return [r for r in roots if r.is_dir()]


def import_models(models_dir, extra_roots=(), progress=None):
    """Finds registry files by name under UVR's model folders (and any extra
    folders), copies those whose checksum matches. Returns what happened."""
    roots = [Path(r) for r in extra_roots if Path(r).is_dir()] + uvr_search_roots()
    wanted = {}
    for m in load_registry():
        for spec in m["files"]:
            wanted[spec["name"]] = (m, spec)
    found = {}
    for root in roots:
        for dirpath, _, filenames in os.walk(root):
            for name in filenames:
                if name in wanted and name not in found:
                    found[name] = Path(dirpath) / name
    report = []
    items = list(found.items())
    for i, (name, src) in enumerate(items):
        m, spec = wanted[name]
        dest = model_dir(models_dir, m) / name
        entry = {"model": m["id"], "file": name, "source": str(src)}
        if verify_file(dest, spec):
            entry["result"] = "already installed"
        elif not verify_file(src, spec, force=True):
            entry["result"] = "skipped: checksum does not match the pinned file"
        else:
            dest.parent.mkdir(parents=True, exist_ok=True)
            tmp = dest.with_name(dest.name + ".part")
            shutil.copyfile(src, tmp)
            os.replace(tmp, dest)
            entry["result"] = "imported" if verify_file(dest, spec, force=True) else "copy failed verification"
        report.append(entry)
        if progress:
            progress((i + 1) / max(len(items), 1))
    return {"searched": [str(r) for r in roots], "files": report}
