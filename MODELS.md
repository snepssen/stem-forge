# Separation models

Generated from `worker/stemforge_worker/models.json` by `scripts/gen-models-md.py`; edit the JSON, not this file.

Stem Forge's code is MIT. The models are not part of it: they are never bundled, only downloaded by the user's explicit **Download** action or imported from an existing Ultimate Vocal Remover 5 install. Every file is pinned by size and SHA-256 and refused if it does not match.

**Flags.** ⚠ marks a model whose terms are not a plain permissive licence: no licence published upstream (*unverified*), a copyleft tag (*GPL-3.0*), or a training-data restriction that may reach the weights (*research-only data*). None of these models is cleared for a commercial release of Stem Forge with the model included; using them on your own music on your own machine is a separate question for each user.

| | Model | Pass | Licence | Default |
|---|---|---|---|---|
| ⚠ | BS-RoFormer (viperx, ep 317, SDR 12.97) (`bs-roformer-viperx-1297`) | vocals | unverified | yes |
| ⚠ | Mel-Band RoFormer (Kimberley Jensen, vocals) (`mel-roformer-kim`) | vocals | GPL-3.0 (flagged) |  |
| ⚠ | MDX23C 8K FFT InstVoc HQ (UVR) (`mdx23c-instvoc-hq`) | vocals | unverified |  |
| ⚠ | HT-Demucs v4, 4 stems (Meta) (`htdemucs`) | instruments | MIT (training-data caveat) | yes |
| ⚠ | HT-Demucs v4, 6 stems (Meta, experimental) (`htdemucs-6s`) | instruments | MIT (training-data caveat) |  |

## BS-RoFormer (viperx, ep 317, SDR 12.97)

- id: `bs-roformer-viperx-1297`, architecture `bs_roformer`, pass: vocals, stems: vocals
- licence: **unverified** ⚠
- No licence file upstream. Published by viperx and distributed by Ultimate Vocal Remover (MIT code) in TRvlvr/model_repo; redistributors describe it as MIT. Treat as unverified for commercial release.
- files:
  - `model_bs_roformer_ep_317_sdr_12.9755.ckpt` (weights, 639,331,213 bytes) sha256 `5b84f37e8d444c8cb30c79d77f613a41c05868ff9c9ac6c7049c00aefae115aa`  
    https://github.com/TRvlvr/model_repo/releases/download/all_public_uvr_models/model_bs_roformer_ep_317_sdr_12.9755.ckpt
  - `model_bs_roformer_ep_317_sdr_12.9755.yaml` (config, 2,273 bytes) sha256 `2bfdd16c656bd9519aba757cc4f8834b7ede675eb1e00ec4772d74ae1c41af7f`  
    https://raw.githubusercontent.com/TRvlvr/application_data/main/mdx_model_data/mdx_c_configs/model_bs_roformer_ep_317_sdr_12.9755.yaml
- found in UVR5 installs as: BS-Roformer-Viperx-1297

## Mel-Band RoFormer (Kimberley Jensen, vocals)

- id: `mel-roformer-kim`, architecture `mel_band_roformer`, pass: vocals, stems: vocals
- licence: **GPL-3.0 (flagged)** ⚠
- The Hugging Face repository is tagged gpl-3.0; some ports say MIT. The weights are not bundled or linked into Stem Forge, but GPL terms may still matter for how you use them. Not the default.
- files:
  - `MelBandRoformer.ckpt` (weights, 913,106,900 bytes) sha256 `87201f4d31afb5bc79993230fc49446918425574db48c01c405e44f365c7559e`  
    https://huggingface.co/KimberleyJSN/melbandroformer/resolve/main/MelBandRoformer.ckpt
  - `config_vocals_mel_band_roformer_kim.yaml` (config, 968 bytes) sha256 `32419582fa8c313199ab49be8f5cb2b5e3860769ca045b4788a960d72140cd39`  
    https://raw.githubusercontent.com/TRvlvr/application_data/main/mdx_model_data/mdx_c_configs/config_vocals_mel_band_roformer_kim.yaml
- found in UVR5 installs as: MB-Roformer-Kim

## MDX23C 8K FFT InstVoc HQ (UVR)

- id: `mdx23c-instvoc-hq`, architecture `mdx23c`, pass: vocals, stems: vocals, instrumental
- licence: **unverified** ⚠
- Trained by the UVR team (aufr33 and others) and distributed in TRvlvr/model_repo with no licence file. UVR's code is MIT. Treat as unverified for commercial release.
- files:
  - `MDX23C-8KFFT-InstVoc_HQ.ckpt` (weights, 448,101,203 bytes) sha256 `49d51472769e34a2501cd1da782346a3212555c3a5619fc2c53507445528d816`  
    https://github.com/TRvlvr/model_repo/releases/download/all_public_uvr_models/MDX23C-8KFFT-InstVoc_HQ.ckpt
  - `model_2_stem_full_band_8k.yaml` (config, 709 bytes) sha256 `451765e869b78dcb9ca9188a74da31f581b7254ff0e8b532aa76b974148de947`  
    https://raw.githubusercontent.com/TRvlvr/application_data/main/mdx_model_data/mdx_c_configs/model_2_stem_full_band_8k.yaml
- found in UVR5 installs as: MDX23C-InstVoc HQ

## HT-Demucs v4, 4 stems (Meta)

- id: `htdemucs`, architecture `htdemucs`, pass: instruments, stems: drums, bass, other, vocals
- licence: **MIT (training-data caveat)** ⚠
- facebookresearch/demucs is MIT and its README covers the pretrained models. They were trained partly on MUSDB18-HQ, whose own terms are research-only; whether that carries to the weights is disputed upstream (adefossez/HTDemucs discussion #1).
- files:
  - `955717e8-8726e21a.th` (weights, 84,141,911 bytes) sha256 `8726e21a993978c7ba086d3872e7608d7d5bfca646ca4aca459ffda844faa8b4`  
    https://dl.fbaipublicfiles.com/demucs/hybrid_transformer/955717e8-8726e21a.th
- found in UVR5 installs as: htdemucs

## HT-Demucs v4, 6 stems (Meta, experimental)

- id: `htdemucs-6s`, architecture `htdemucs`, pass: instruments, stems: drums, bass, other, vocals, guitar, piano
- licence: **MIT (training-data caveat)** ⚠
- As htdemucs. Upstream calls the piano stem weak; guitar is usable.
- files:
  - `5c90dfd2-34c22ccb.th` (weights, 54,996,327 bytes) sha256 `34c22ccb381c6f9fdbf324f04e1e2fe21aaaf293f5ded163a162697ff9a02ddd`  
    https://dl.fbaipublicfiles.com/demucs/hybrid_transformer/5c90dfd2-34c22ccb.th
- found in UVR5 installs as: htdemucs_6s

## Sources consulted (December 2026)

- https://huggingface.co/adefossez/HTDemucs/discussions/1
- https://huggingface.co/KimberleyJSN/melbandroformer
- https://huggingface.co/audiojs/mel-roformer
- https://huggingface.co/rtikw/localmusic-assets
- https://huggingface.co/AEmotionStudio/roformer-models/blob/main/README.md
- https://huggingface.co/Sucial/Chorus_Male_Female_BS_Roformer
- https://huggingface.co/kickvn/htdemucs-onnx
