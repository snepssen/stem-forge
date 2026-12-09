#!/usr/bin/env python3
# Writes MODELS.md from worker/stemforge_worker/models.json, so the licence
# record always matches what the app actually uses.
import json
from pathlib import Path

root = Path(__file__).resolve().parent.parent
reg = json.loads((root / "worker/stemforge_worker/models.json").read_text())
PERMISSIVE = {"MIT", "Apache-2.0", "BSD-3-Clause"}
SOURCES = [
    "https://huggingface.co/adefossez/HTDemucs/discussions/1",
    "https://huggingface.co/KimberleyJSN/melbandroformer",
    "https://huggingface.co/audiojs/mel-roformer",
    "https://huggingface.co/rtikw/localmusic-assets",
    "https://huggingface.co/AEmotionStudio/roformer-models/blob/main/README.md",
    "https://huggingface.co/Sucial/Chorus_Male_Female_BS_Roformer",
    "https://huggingface.co/kickvn/htdemucs-onnx",
]
out = ["# Separation models", "",
       "Generated from `worker/stemforge_worker/models.json` by `scripts/gen-models-md.py`; edit the JSON, not this file.", "",
       "Stem Forge's code is MIT. The models are not part of it: they are never bundled, only downloaded by the "
       "user's explicit **Download** action or imported from an existing Ultimate Vocal Remover 5 install. Every file "
       "is pinned by size and SHA-256 and refused if it does not match.", "",
       "**Flags.** ⚠ marks a model whose terms are not a plain permissive licence: no licence published upstream "
       "(*unverified*), a copyleft tag (*GPL-3.0*), or a training-data restriction that may reach the weights "
       "(*research-only data*). None of these models is cleared for a commercial release of Stem Forge with the model "
       "included; using them on your own music on your own machine is a separate question for each user.", "",
       "| | Model | Pass | Licence | Default |", "|---|---|---|---|---|"]
for m in reg["models"]:
    flag = "" if m["license"] in PERMISSIVE else "⚠"
    out.append(f"| {flag} | {m['name']} (`{m['id']}`) | {m['pass']} | {m['license']} | {'yes' if m.get('default') else ''} |")
for m in reg["models"]:
    out += ["", f"## {m['name']}", "", f"- id: `{m['id']}`, architecture `{m['arch']}`, pass: {m['pass']}, stems: {', '.join(m['stems'])}",
            f"- licence: **{m['license']}**{' ⚠' if m['license'] not in PERMISSIVE else ''}", f"- {m['license_note']}", "- files:"]
    for f in m["files"]:
        out.append(f"  - `{f['name']}` ({f['role']}, {f['size']:,} bytes) sha256 `{f['sha256']}`  \n    {f['url']}")
    if m.get("uvr_names"):
        out.append(f"- found in UVR5 installs as: {', '.join(m['uvr_names'])}")
out += ["", "## Sources consulted (December 2026)", ""] + [f"- {s}" for s in SOURCES] + [""]
(root / "MODELS.md").write_text("\n".join(out))
print("wrote MODELS.md")
