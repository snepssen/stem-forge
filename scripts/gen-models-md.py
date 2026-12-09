#!/usr/bin/env python3
# Writes MODELS.md from worker/stemforge_worker/models.json, so the licence
# record always matches what the app actually uses.
import json
from pathlib import Path

root = Path(__file__).resolve().parent.parent
reg = json.loads((root / "worker/stemforge_worker/models.json").read_text())
bench_path = root / "worker/stemforge_worker/benchmarks.json"
bench = json.loads(bench_path.read_text()) if bench_path.is_file() else {"models": {}}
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
       "is pinned by size and SHA-256 and refused if it does not match. The app's Components window shows the same "
       "facts, opens on first launch, and lets the user choose one model per step.", "",
       "**Flags.** ⚠ marks a model whose terms are not a plain permissive licence: no licence published upstream "
       "(*none published*), a copyleft tag (*GPL-3.0*), or a training-data restriction that may reach the weights "
       "(*MIT, data caveat*). None of these models is cleared for a commercial release of Stem Forge with the model "
       "included; using them on your own music on your own machine is a separate question for each user.", "",
       "| | Model | Pass | Licence | Openness | Speed | Separation (SDR) | Default |", "|---|---|---|---|---|---|---|---|"]
for m in reg["models"]:
    flag = "" if m.get("license_class") == "permissive" else "⚠"
    b = bench["models"].get(m["id"])
    speed = f"{b['speed_x_realtime']:g}× real time" if b else "not measured"
    score = ", ".join(f"{k} {v:.1f} dB" for k, v in b["sdr_db"].items()) if b else "not measured"
    openness = "open source" if m.get("openness") == "open-source" else "open weights"
    out.append(f"| {flag} | {m['name']} (`{m['id']}`) | {m['pass']} | {m['license']} | {openness} | {speed} | {score} | {'yes' if m.get('default') else ''} |")
if bench.get("machine"):
    out += ["", f"Measured by `scripts/bench-models.py` on {bench['machine']} ({', '.join(sorted({b['device'] for b in bench['models'].values()}))}): "
            f"{bench['material']}. Separation is SDR in dB against Suno's own stems, higher is better; speed is seconds of "
            "audio per second of processing, higher is faster, after an untimed warm-up. Step 1 models are scored on the full "
            "mix, step 2 models on the true instrumental."]
for m in reg["models"]:
    out += ["", f"## {m['name']}", "", f"- id: `{m['id']}`, architecture `{m['arch']}`, pass: {m['pass']}, stems: {', '.join(m['stems'])}",
            f"- licence: **{m['license']}**{'' if m.get('license_class') == 'permissive' else ' ⚠'} ({reg['license_classes'][m['license_class']]})",
            f"- {m['license_note']}", f"- {m.get('summary', '')}", f"- made by: {m.get('maker', '')}",
            f"- openness: {'open source' if m.get('openness') == 'open-source' else 'open weights'}. {m.get('openness_note', '')}", "- files:"]
    for f in m["files"]:
        out.append(f"  - `{f['name']}` ({f['role']}, {f['size']:,} bytes) sha256 `{f['sha256']}`  \n    {f['url']}")
    if m.get("uvr_names"):
        out.append(f"- found in UVR5 installs as: {', '.join(m['uvr_names'])}")
out += ["", "## Sources consulted (December 2026)", ""] + [f"- {s}" for s in SOURCES] + [""]
(root / "MODELS.md").write_text("\n".join(out))
print("wrote MODELS.md")
