# Stem Forge worker — MIT licence.
#
# THE ONLY NETWORK CODE IN STEM FORGE. It does two things:
#
# 1. download_model: only when the user presses Download (or Update) for a
#    named model and confirms the URL, size and licence the app shows them.
#    It fetches exactly the pinned URLs, writes to a .part file, and keeps the
#    file only if its size and SHA-256 match.
# 2. check_updates: at start, if the user leaves "Check for model updates" on
#    (D15). One GET of the model list at the address set in the app, nothing
#    sent but the request; the list is validated and kept only if it is newer.
#
# No other module imports this one; the worker imports it lazily inside those
# two methods, so a separation never loads urllib's networking at all.
import hashlib
import os
import urllib.request
from pathlib import Path

from . import registry

USER_AGENT = "StemForge"  # deliberately carries no version or identity
MAX_LIST_BYTES = 2 << 20


def check_updates(url, models_dir):
    """Fetches the published model list and keeps it if it is newer than the
    one in effect. Reports new models and models whose files changed."""
    from urllib.parse import urlparse
    u = urlparse(url)
    local_dev = u.scheme == "http" and u.hostname in ("localhost", "127.0.0.1")
    if u.scheme != "https" and not local_dev:
        raise ValueError("the update address must be https://")
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=15) as resp:
        body = resp.read(MAX_LIST_BYTES + 1)
    if len(body) > MAX_LIST_BYTES:
        raise ValueError("the model list is larger than 2 MB; refused")
    import json
    doc = registry.validate(json.loads(body))
    before = {m["id"]: m for m in registry.load_registry(models_dir)}
    have = registry.current_revision()
    result = {"revision": have, "remote_revision": doc["revision"], "applied": False,
              "new_models": [], "updated_models": []}
    if doc["revision"] <= have:
        return result
    cache = Path(os.environ[registry.CACHE_ENV])
    cache.parent.mkdir(parents=True, exist_ok=True)
    tmp = cache.with_name(cache.name + ".part")
    tmp.write_bytes(body)
    os.replace(tmp, cache)
    result["applied"] = True
    result["revision"] = doc["revision"]
    for m in doc["models"]:
        old = before.get(m["id"])
        if old is None:
            result["new_models"].append(m["id"])
        elif registry._pins(old) != registry._pins(m):
            result["updated_models"].append(m["id"])
    return result


def download_model(models_dir, model_id, progress=None):
    # The newest entry: for a model with an update, that is the update.
    model = registry.model_by_id(model_id, models_dir, newest=True)
    dest_dir = registry.model_dir(models_dir, model)
    created = not dest_dir.exists()
    dest_dir.mkdir(parents=True, exist_ok=True)
    try:
        return _download(model, dest_dir, progress)
    except BaseException:
        # Leave nothing half-done behind: no .part files, no empty folder.
        for p in dest_dir.glob("*.part"):
            p.unlink(missing_ok=True)
        if created and not any(dest_dir.iterdir()):
            dest_dir.rmdir()
        raise


def _download(model, dest_dir, progress):
    model_id = model["id"]
    total = sum(s["size"] for s in model["files"])
    done = 0
    results = []
    for spec in model["files"]:
        dest = dest_dir / spec["name"]
        if registry.verify_file(dest, spec):
            done += spec["size"]
            results.append({"file": spec["name"], "result": "already installed"})
            continue
        part = dest.with_name(dest.name + ".part")
        h = hashlib.sha256()
        req = urllib.request.Request(spec["url"], headers={"User-Agent": USER_AGENT})
        with urllib.request.urlopen(req, timeout=60) as resp, open(part, "wb") as out:
            while True:
                chunk = resp.read(1 << 20)
                if not chunk:
                    break
                out.write(chunk)
                h.update(chunk)
                done += len(chunk)
                if progress:
                    progress(min(done / total, 1.0))
        size = part.stat().st_size
        if size != spec["size"] or h.hexdigest() != spec["sha256"]:
            part.unlink(missing_ok=True)
            raise ValueError(f"{spec['name']}: download does not match the pinned checksum "
                             f"(got {size} bytes, sha256 {h.hexdigest()[:12]}…); nothing was installed")
        os.replace(part, dest)
        registry.verify_file(dest, spec, force=True)
        results.append({"file": spec["name"], "result": "downloaded and verified"})
    # After an update, the previous version's files are no longer pinned.
    keep = {s["name"] for s in model["files"]}
    for p in dest_dir.iterdir():
        base = p.name.removesuffix(".verified")
        if p.is_file() and base not in keep:
            p.unlink()
            if not p.name.endswith(".verified"):
                results.append({"file": p.name, "result": "removed (previous version)"})
    return {"model": model_id, "files": results}
