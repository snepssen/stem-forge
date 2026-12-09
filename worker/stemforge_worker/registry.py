# Stem Forge worker — MIT licence.
# The model registry (models.json) and the local model store. A model is
# "installed" when every one of its files sits in <models_dir>/<id>/ with the
# pinned size and SHA-256. Hashing 600 MB takes a couple of seconds, so a
# verified file leaves a stamp (size + mtime + hash) and is re-hashed only if
# those change.
import json
import os
import re
import shutil
from pathlib import Path

from . import wavio

REGISTRY_PATH = Path(__file__).with_name("models.json")
BENCHMARKS_PATH = Path(__file__).with_name("benchmarks.json")

# A newer model list fetched by the update check (download.check_updates).
# The app tells the worker where it keeps it; without it, only the list
# shipped with the app is used.
CACHE_ENV = "STEMFORGE_REGISTRY_CACHE"

SUPPORTED_ARCHS = {"bs_roformer", "mel_band_roformer", "mdx23c", "htdemucs"}
PASSES = {"vocals", "instruments"}
LICENSE_CLASSES = {"permissive", "permissive-caveat", "no-licence", "copyleft", "non-commercial"}
_ID = re.compile(r"^[a-z0-9][a-z0-9-]{0,63}$")
_SHA = re.compile(r"^[0-9a-f]{64}$")


class RegistryError(ValueError):
    pass


def validate(doc):
    """A model list is accepted only if every entry is something this
    version of Stem Forge can run, pinned by size and SHA-256, fetched over
    HTTPS into a plain file name. Raises RegistryError otherwise."""
    if not isinstance(doc, dict) or doc.get("schema") != 1 or not isinstance(doc.get("revision"), int):
        raise RegistryError("not a Stem Forge model list (schema 1 with a revision)")
    models = doc.get("models")
    if not isinstance(models, list) or not models:
        raise RegistryError("no models")
    seen = set()
    for m in models:
        mid = m.get("id") if isinstance(m, dict) else None
        if not isinstance(mid, str) or not _ID.match(mid) or mid in seen:
            raise RegistryError(f"bad or repeated model id {mid!r}")
        seen.add(mid)
        if m.get("pass") not in PASSES or m.get("arch") not in SUPPORTED_ARCHS:
            raise RegistryError(f"{mid}: unsupported pass or architecture")
        if m.get("license_class") not in LICENSE_CLASSES:
            raise RegistryError(f"{mid}: unknown licence class")
        for key in ("name", "license", "license_note"):
            if not isinstance(m.get(key), str):
                raise RegistryError(f"{mid}: missing {key}")
        files = m.get("files")
        if not isinstance(files, list) or not files:
            raise RegistryError(f"{mid}: no files")
        for f in files:
            name = f.get("name") if isinstance(f, dict) else None
            if (not isinstance(name, str) or not name or "/" in name or "\\" in name or name.startswith(".")
                    or not isinstance(f.get("size"), int) or f["size"] <= 0
                    or not isinstance(f.get("sha256"), str) or not _SHA.match(f["sha256"])
                    or not isinstance(f.get("url"), str) or not f["url"].startswith("https://")
                    or f.get("role") not in ("weights", "config")):
                raise RegistryError(f"{mid}: bad file entry {name!r}")
    return doc


def bundled():
    with open(REGISTRY_PATH) as f:
        return json.load(f)


def cached():
    """The fetched list, if there is one, it is valid, and it is newer than
    the list shipped with the app."""
    path = os.environ.get(CACHE_ENV)
    if not path or not Path(path).is_file():
        return None
    try:
        doc = validate(json.loads(Path(path).read_text()))
    except (ValueError, OSError):
        return None
    return doc if doc["revision"] > bundled()["revision"] else None


def current_revision():
    c = cached()
    return c["revision"] if c else bundled()["revision"]


def _pins(model):
    return sorted((f["name"], f["sha256"]) for f in model["files"])


def _installed(models_dir, model):
    d = model_dir(models_dir, model)
    return all(verify_file(d / spec["name"], spec) for spec in model["files"])


def load_registry(models_dir=None):
    """The models in effect. With a newer fetched list, its entries win,
    except that a model installed under the old pins keeps running on them
    (and carries the newer entry as "update") until the user updates it."""
    local = bundled()["models"]
    remote_doc = cached()
    if remote_doc is None:
        return [dict(m) for m in local]
    by_id = {m["id"]: m for m in local}
    out = []
    for r in remote_doc["models"]:
        l = by_id.pop(r["id"], None)
        if l is None or _pins(l) == _pins(r) or models_dir is None:
            out.append(dict(r))
        elif _installed(models_dir, r) or not _installed(models_dir, l):
            out.append(dict(r))
        else:
            out.append(dict(l, update=r))
    out += [dict(m) for m in by_id.values()]
    return out


def license_classes():
    c = cached()
    return (c or bundled()).get("license_classes", {}) or bundled().get("license_classes", {})


def benchmarks():
    """Measurements written by scripts/bench-models.py: every installed model
    on the same Suno material, so they can be compared with each other."""
    if not BENCHMARKS_PATH.is_file():
        return {"models": {}}
    with open(BENCHMARKS_PATH) as f:
        return json.load(f)


def model_by_id(model_id, models_dir=None, newest=False):
    for m in load_registry(models_dir):
        if m["id"] == model_id:
            return m.get("update", m) if newest else m
    raise KeyError(f"unknown model {model_id!r}")


def default_model(pass_name, models_dir=None):
    for m in load_registry(models_dir):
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
        "update_available": "update" in model,
        # Only what is not already there: files the update shares are kept.
        "update_bytes": sum(s["size"] for s in model["update"]["files"] if not verify_file(d / s["name"], s))
                        if "update" in model else 0,
        "update_urls": [s["url"] for s in model["update"]["files"]] if "update" in model else [],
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
