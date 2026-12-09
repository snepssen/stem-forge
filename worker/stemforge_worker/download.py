# Stem Forge worker — MIT licence.
#
# THE ONLY NETWORK CODE IN STEM FORGE.
#
# It runs only when the user presses Download for a named model and confirms
# the URL, size and licence the app shows them. It fetches exactly the URLs
# pinned in models.json, writes to a .part file, and keeps the file only if its
# size and SHA-256 match. No other module imports this one; the worker imports
# it lazily inside the download method, so a separation never loads urllib's
# networking at all (checked by tests/test_no_network.py).
import hashlib
import os
import urllib.request
from pathlib import Path

from . import registry

USER_AGENT = "StemForge-model-download"  # deliberately carries no version or identity


def download_model(models_dir, model_id, progress=None):
    model = registry.model_by_id(model_id)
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
    return {"model": model_id, "files": results}
