# VapourSynth for mpv (macOS Apple Silicon)

A portable, Apple Silicon (`arm64`) VapourSynth video processing, restoration, and analysis environment integrated directly into `~/.config/mpv/VapourSynth/`. It powers cadence detection for `deint.lua`, HDR curve analysis for `auto_brightness`, live `--vf=vapoursynth` previewing, and full offline DVD/BD restoration encodes via `vspipe` → `ffmpeg`.

---

## Table of Contents

1. [Requirements & Quick Setup](#1-requirements--quick-setup)
2. [Directory Layout](#2-directory-layout)
3. [Quick Start Examples](#3-quick-start-examples)
4. [`vsprocess` Reference](#4-vsprocess-reference)
5. [Other Tools (`vsdetect`, `vstest`, `vspreview`)](#5-other-tools-vsdetect-vstest-vspreview)
6. [Presets Reference (`presets/`)](#6-presets-reference-presets)
7. [AI Models (`models/`)](#7-ai-models-models)
8. [Shell & mpv Integration](#8-shell--mpv-integration)
9. [Troubleshooting](#9-troubleshooting)
10. [Uninstalling](#10-uninstalling)
11. [Credits & Model Sources](#11-credits--model-sources)

---

## 1. Requirements & Quick Setup

- **Hardware / OS:** Apple Silicon Mac (`arm64`), macOS
- **System packages:** Python **3.11+**, `ffmpeg`, and `mkvtoolnix`:
  ```bash
  brew install ffmpeg mkvtoolnix
  ```

Run the online installer inside `~/.config/mpv/VapourSynth/`:

```bash
chmod +x ~/.config/mpv/VapourSynth/setup.sh
~/.config/mpv/VapourSynth/setup.sh
source ~/.zshrc
```

What `setup.sh` does:
1. Creates `~/.config/mpv/VapourSynth/venv` and installs the pinned Python packages from PyPI (including `VapourSynth==79`, JET packages, `vspreview`, `PyQt6`, and `vs_temporalfix==2.4.2 --no-deps`).
2. Downloads and SHA-256-verifies the essential `nnedi3_weights.bin` (~13 MB) if missing, and symlinks `/usr/local/share/nnedi3/nnedi3_weights.bin`.
3. Wires the new `venv/` back to the backed-up core dylibs (`lib/libvapoursynth.4.dylib`, `lib/libvapoursynthfilters.dylib`, `lib/libvsscript.dylib`) and wheel plugins (`plugins/pip/`).
4. Creates `plugins/models` and `plugins/libvulkan.1.4.341.dylib`, and patches `scripts/MoltenVK_icd.json` to use `../lib/libMoltenVK.dylib`.
5. Appends the `# VapourSynth bundle` environment block (`PATH`, `PYTHONPATH`, `DYLD_LIBRARY_PATH`, `VK_ICD_FILENAMES`, `NNEDI3_WEIGHTS`, aliases) to `~/.zshrc`.
6. Runs `bin/vstest` to confirm the installation is healthy.

---

## 2. Directory Layout

```text
~/.config/mpv/VapourSynth/
├── bin/
│   ├── vsprocess          # All-in-one DVD/BD restoration & encoding pipeline
│   ├── gen-vpy.py         # VapourSynth script generator called by vsprocess
│   ├── vsdetect           # Cadence, field order, and media metadata scanner
│   ├── vstest             # Diagnostic & automated test suite
│   └── vspreview          # Launcher wrapper for the interactive GUI previewer
├── lib/
│   ├── pip/               # Sidecar dylibs for backed-up akarin & mvutensils plugins
│   ├── libvapoursynth.4.dylib        # VapourSynth Core R79 (symlinked into venv)
│   ├── libvapoursynthfilters.dylib   # Built-in VS filters (symlinked into venv)
│   ├── libvsscript.dylib             # VSScript library (symlinked into venv)
│   ├── libMoltenVK.dylib             # Vulkan-over-Metal driver for Apple Silicon
│   ├── libvulkan.dylib               # Vulkan loader
│   ├── libonnxruntime.*.dylib        # ONNX Runtime (CoreML backend)
│   └── libncnn.*.dylib               # NCNN runtime
├── plugins/
│   ├── *.dylib            # Compiled C++ VapourSynth plugins & support libs
│   └── pip/               # Backed-up wheel plugins (akarin, vszip, znedi3, zsmooth, edgemasks, mvutensils, vsanalog)
├── presets/
│   ├── chroma.vpy         # Chroma shift & cleanup
│   ├── deband.vpy         # Masked vszip.Deband + retinex/Kirsch detail mask + adaptive grain
│   ├── deinterlace.vpy    # QTGMC, Bwdif, VIVTC IVTC, and hybrid FrameEval bob
│   ├── denoise.vpy        # BM3D / VBM3D, DFTTest, Deblock, SmartMedian chroma cleanup
│   ├── interp.vpy         # mvtools (default, 10/16-bit), svp (auto-routes >8-bit), rife
│   ├── linethin.vpy       # Anime line thinning
│   ├── restore.vpy        # Reference modular restoration script
│   ├── tdeintmod.vpy      # Live deinterlacing preset used by deint.lua
│   └── upscale.vpy        # artcnn, span (FP16), animejanai_sd (FP16), animejanai, ani4k, anitoon, cugan, dpir, scunet
├── scripts/
│   ├── MoltenVK_icd.json  # Vulkan ICD manifest pointing to ../lib/libMoltenVK.dylib
│   ├── vsload.py          # Safe per-core plugin & preset loader
│   ├── havsfunc.py        # Community helpers (QTGMC, etc.)
│   ├── mvsfunc.py         # Mawen1250 helpers
│   ├── adjust.py          # Tweak() color adjustment helper
│   └── vsmlrt.py          # ML runtime wrapper (CoreML / ONNX)
├── models/                # Local AI models (gitignored; nnedi3 auto-downloaded by setup.sh)
├── venv/                  # Python virtualenv (gitignored; created by setup.sh)
├── setup.sh               # In-place online installer
├── uninstall.sh.zip       # Zipped uninstaller (extract and run to remove)
├── AGENTS.md              # Technical reference & gotchas for AI assistants / maintainers
└── README.md              # This guide
```

*(Legacy bundle-packaging scripts `collect-bundle.sh` and `collect-bundle-online.sh` are archived in `../archive/vapoursynth/`.)*

---

## 3. Quick Start Examples

```bash
# Inspect source cadence, field order, resolution, and recommended mode
vsdetect "movie.mkv"
vsprocess "movie.mkv" --info

# Quick 150-frame test encode (frames 1000–1150)
vsprocess "episode.mkv" --test

# Live preview directly in mpv without writing a file
vsprocess "episode.mkv" --mpv

# DVD anime: IVTC + deband + 2x ArtCNN R8F64 + SVT-AV1 CRF 12
vsprocess "dvd.mkv" "out.mkv" --ivtc --deband --upscale-2 --model artcnn

# Interlaced cel-animation DVD: QTGMC without temporal ghosting
vsprocess "cel.mkv" "out.mkv" --bob --nnedi3fix

# Mixed film/video DVD: 2-pass archival VFR bob (requires libtivtc)
vsprocess "hybrid.mkv" "out.mkv" --vfr

# Preview a .vpy script frame-by-frame in the GUI
vspreview ~/.config/mpv/VapourSynth/presets/restore.vpy

# Run full diagnostic suite
vstest
```

---

## 4. `vsprocess` Reference

### Execution Modes
| Flag | Description |
| :--- | :--- |
| `output.mkv` | Full encode to file |
| `--mpv [mpv flags]` | Pipe live VapourSynth output directly into `mpv` |
| `--test` | Quick test encode of frames `1000–1150` |
| `--dry-run` | Generate `.vpy` script and print commands without encoding |
| `--info` | Print detected source info & auto-selected mode, then exit |
| `--batch PATH...` | Queue/batch process multiple files or folders |

### Deinterlacing & Cadence Modes
| Flag | Mode | Output | Notes |
| :--- | :--- | :--- | :--- |
| `--progressive` | Mode 0 | Native FPS | Skip deinterlacing |
| `--ivtc` | Mode 1 | `23.976 fps` | Force 3:2 pulldown recovery via `VIVTC` |
| `--interlaced` / `--bob` | Mode 2 | `59.94 fps` | Fluid double-rate `QTGMC` (`EEDI3+NNEDI3`) |
| `--bwdif` | Mode 2b | `59.94 fps` | Fast spatial-only `Bwdif` bob (no `nnedi3` needed) |
| `--vfr` | Mode 3 | VFR (`23.976/29.97/59.94`) | 2-pass `TIVTC` timecode generation + combed-frame bob |
| `--hybrid` | Mode 4 | `59.94 fps` | `VFM` field-match + bob only combed frames (combine with `--bwdif` for speed) |

> **Cel animation tip:** Add `--nnedi3fix` with `--bob` / `--hybrid` to disable `QTGMC` temporal motion estimation (`TR0=TR1=TR2=0`), preventing ghosting on 2D cel animation.

### Cleanup, Scaling & AI Models
| Flag | Default | Description |
| :--- | :--- | :--- |
| `--start` / `--end` / `--duration` | full clip | Trim by seconds or `HH:MM:SS` |
| `--crop L:R:T:B` | off | Crop edges (e.g. `8:8:0:0`) |
| `--upscale-N` | `1` | Integer upscale multiplier (`--upscale-2` activates 2× AI upscaling) |
| `--model NAME` | `artcnn` | `artcnn`, `animejanai`, `ani4k`, `cugan`, `dpir`, `scunet`, `none` |
| `--artcnn-model NAME` | `ArtCNN_R8F64` | ArtCNN model enum name |
| `--no-model` | off | Use `Spline36` instead of AI upscaling |
| `--upscale-skip-above N` | `0` | Skip AI upscaling above input height `N` |
| `--pre-downscale-height N` | `0` | Downscale to height `N` before upscaling |
| `--output-max-height N` | `0` | Cap final output height |
| `--deband` | off | Masked `vszip.Deband` (`--deband-range`, `--deband-thr`, `--deband-grain`, `--deband-edge-thr`, `--deband-detail-thr`, `--deband-feather`) |
| `--denoise` | off | Denoise (`--denoise-method`: `dfttest`, `vbm3d`, `bm3d`, `bm3d_fast`, `none`) |
| `--deblock` | off | Enable `Deblock` in the denoise pass (`--deblock-quant`, default `24`) |
| `--chroma-shift` / `--cnr` | off | Opt-in `-0.5px` chroma realignment / `Cnr2` chroma noise reduction |
| `--chroma-cleanup` | off | Opt-in `zsmooth.SmartMedian` chroma cleanup (`--chroma-radius`, `--chroma-threshold`) |

### Encoder, Audio & Debug
| Flag | Default | Description |
| :--- | :--- | :--- |
| `--encoder NAME` | `libsvtav1` | `libsvtav1`, `libx264`, `libx265`, `prores_ks`, `hevc_vt`, `h264_vt`, `prores_vt` |
| `--crf N` / `--preset X` | `12` / `4` | Quality and encoder speed preset |
| `--audio-track N` / `--sub-track N` | all | Select specific tracks |
| `--no-audio` / `--no-subs` | keep | Drop audio or subtitle streams |
| `--audio-flac` / `--audio-aac` / `--audio-opus` | copy | Transcode audio (FLAC lossless, AAC 256k, Opus 128k VBR) |
| `--output-dir DIR` | source dir | Output destination directory |
| `--debug` / `--keep-temp` | off | Write `vsprocess_debug.log` / keep Mode 3 temp files |

---

## 5. Other Tools (`vsdetect`, `vstest`, `vspreview`)

- **`vsdetect <input> [--fast]`:** Runs `ffprobe` + `ffmpeg idet` and prints a pipe-delimited summary (`WIDTH|HEIGHT|CODEC|FPS_R|FPS_FLOAT|FO|SAR|DURATION|STATUS|DETECTED_FO|I_RATIO|P_RATIO|REP_RATIO`). Used directly by `scripts/deint.lua` and `vsprocess`.
- **`vstest`:** Verifies Apple Silicon environment, `ffmpeg`/`mkvmerge` encoders, MoltenVK ICD chain, `nnedi3` weights, `plugins/pip/` and core dylibs, Python imports, `vsload` idempotency, filter graph tests, `vsdetect`, `vsprocess` dry-runs/encodes, and CoreML AI model inference.
- **`vspreview <script.vpy>`:** Launches the PyQt6 interactive frame previewer using the bundle's `venv`.

---

## 6. Presets Reference (`presets/`)

Presets can be imported from any `.vpy` script via `vsload.preset('<name>')`:

- **`interp.vpy` — Frame Interpolation:**
  - Defaults to **`method='mvtools'`** (`core.mv.FlowFPS`), which natively preserves **8-bit, 10-bit, and 16-bit** input.
  - **`method='svp'`** automatically routes `>8-bit` clips to `mvtools` (because SVPFlow only accepts 8-bit `YUV420P8` / `YUV444P8`). Pass `method='svp_8bit'` to force 8-bit SVPFlow.
  - **`method='rife'`** uses CoreML AI interpolation with `SCDetect` (`rife_model='v4_25'` default; also `'v4_25_lite'`, `'v4_25_heavy'`, `'v4_26'`, `'v4_26_heavy'`).
- **`upscale.vpy` — AI Super-Resolution & Restoration:**
  - Engines: `'artcnn'`, `'span'` (`span_model='balanced'` | `'balanced_sharp'` | `'perf'` | `'perf_sharp'`, FP16), `'animejanai_sd'` (FP16), `'animejanai'`, `'ani4k'`, `'anitoon'` (`anitoon_model='s'` | `'m'`), `'cugan'`, `'dpir'`, `'scunet'`, `'none'`.
  - Automatically detects color matrix via `_Matrix` frame property (falling back to `170m`/BT.601 for SD `≤576p`, `709` for HD/UHD).
- **`deinterlace.vpy`:** `QTGMC`, `Bwdif`, `VIVTC` IVTC, and hybrid `_Combed` `FrameEval` bob.
- **`deband.vpy`:** `vszip.Deband` protected by a `retinex.MSRCP` + `edgemasks.Kirsch` detail mask, plus optional `adg.Mask` adaptive grain.
- **`denoise.vpy`:** 16-bit `bm3d` / `vbm3d` / `bm3d_fast`, `dfttest`, `deblock`, and `zsmooth.SmartMedian` chroma cleanup.
- **`tdeintmod.vpy`:** Used by mpv's `scripts/deint.lua` for live deinterlacing.
- **`chroma.vpy` / `linethin.vpy` / `restore.vpy`:** Standalone chroma alignment, line thinning, and full restoration template.

---

## 7. AI Models (`models/`)

`models/` is gitignored so the repository stays lightweight. Download only what you need from [Credits & Model Sources](#11-credits--model-sources).

### Installed Models
| Folder | Approx. Size | Contents | Best Use Case |
| :--- | ---: | :--- | :--- |
| `nnedi3/` | 13 MB | `nnedi3_weights.bin` | Required by `nnedi3` / `znedi3` / `QTGMC` / `deint.lua` (auto-downloaded by `setup.sh`) |
| `ArtCNN/` | 206 MB | `C4F16/C4F32` (+ `DN`/`DS`), `R8F64` (+ `Chroma`/`JPEG`), `R16F96` (+ `Chroma`), `Experiments/` | Primary 2× anime luma upscaler (`engine='artcnn'`) |
| `SPAN/` | 5.2 MB | `AnimeJaNai HD V3.1` (`Performance`, `Balanced`, `Sharp1`, FP16) | Modern HD anime 2× RGB upscaler (`engine='span'`, `vs.RGBH`) |
| `RealESRGANv2/` | 12 MB | `Ani4Kv2`, `animejanaiV2/V3-HD`, `animejanai SD V1beta34` (FP16) | Anime 2× upscaling (`'ani4k'`, `'animejanai'`, `'animejanai_sd'`) |
| `anitoon/` | 101 MB | `RPLKSRS_242500` (S), `RPLKSR_197500` (M), `RPLKSRL_280K` (L) | Heavy RGB anime restoration (`engine='anitoon'`; skip `L_280K` in FP16) |
| `cugan/` | 55 MB | `up2x/3x/4x-latest-*` | Classic anime 2×/3×/4× upscaler (`engine='cugan'`) |
| `dpir/` | 498 MB | `drunet_color`, `drunet_gray`, `drunet_deblocking_*` | Fast live-action denoiser & deblocker (~85% of SCUNet at lower cost) |
| `scunet/` | 574 MB | `scunet_color/gray_{15,25,50}`, `scunet_color_real_{psnr,gan}` | Heavy blind live-action denoiser (slow on M2) |
| `oidn/` | 4.7 MB | `rt_ldr.onnx`, `rt_ldr_small.onnx` | Intel Open Image Denoise (CGI / live-action; mod16 `RGBS`) |
| `rife/` | 169 MB | `v4.25`, `v4.25_lite`, `v4.25_heavy`, `v4.26`, `v4.26_heavy` | AI frame interpolation (`method='rife'`; `v4.25` default) |
| `safa/` | 113 MB | `safa_v0.5_{adaptive,adaptive1x,non_adaptive}.onnx` | Experimental video enhancement / motion deblurring |
| `temporalfix/` | 3.4 MB | `temporalfix_s{1,2,3}_*.onnx` (FP16) | AI temporal stabilization for `vs_temporalfix` |

### Optional Models

| Model | Download Size | Best Use Case | Apple Silicon Notes |
| :--- | ---: | :--- | :--- |
| **`SwinIR`** (`swinir_v1.7z`) | 1.08 GB | Live-action 2×/4× transformer upscaling (brick, foliage, text) | Extremely slow (high RAM + compute); offline only |
| **`waifu2x swin_unet`** (`waifu2x_swin_unet_v5.7z`) | 424 MB | Manga/print scans (`art_scan`) & clean live-action (`photo_v2`) | Slow; offline batching only |

---

## 8. Shell & mpv Integration

`setup.sh` configures these exports and aliases in `~/.zshrc`:
- `VK_ICD_FILENAMES="$HOME/.config/mpv/VapourSynth/scripts/MoltenVK_icd.json"`
- `NNEDI3_WEIGHTS="$HOME/.config/mpv/VapourSynth/models/nnedi3/nnedi3_weights.bin"`
- `DYLD_LIBRARY_PATH` pointing to both `venv/.../vapoursynth` and `VapourSynth/lib`
- `PATH` including `VapourSynth/bin`, and `PYTHONPATH` pointing to `VapourSynth/scripts`
- Aliases: `vspipe`, `vspreview`

**Where mpv uses VapourSynth:**
- `scripts/deint.lua` calls `VapourSynth/bin/vsdetect` and `VapourSynth/presets/tdeintmod.vpy`.
- `scripts/auto_brightness/hdr_analyse.py` re-execs into `VapourSynth/venv/bin/python` to run `vs_placebo` HDR analysis.
- Live `--vf=vapoursynth` filters require an `mpv.app` built with VapourSynth support (see `../archive/build-mpv-custom.sh`).

---

## 9. Troubleshooting

| Symptom | Cause | Fix |
| :--- | :--- | :--- |
| `QTGMC` / `nnedi3` file-not-found | Missing `/usr/local/share/nnedi3/nnedi3_weights.bin` symlink | `sudo mkdir -p /usr/local/share/nnedi3 && sudo ln -sf ~/.config/mpv/VapourSynth/models/nnedi3/nnedi3_weights.bin /usr/local/share/nnedi3/nnedi3_weights.bin` (or use `--bwdif`) |
| `vspipe: command not found` / dylib error | Shell exports not loaded | Run `source ~/.zshrc` or use `~/.config/mpv/VapourSynth/venv/bin/vspipe` |
| Vulkan / `vs_placebo` error | Bad `MoltenVK_icd.json` path | Verify `scripts/MoltenVK_icd.json` has `"library_path": "../lib/libMoltenVK.dylib"` and run `vstest` |
| Mode 3 fails (`missing 'tivtc'`) | `libtivtc.dylib` absent | Verify `plugins/libtivtc.dylib` exists (`vivtc` cannot generate VFR timecodes) |
| Live-action denoising crawls on M2 | `SCUNet` transformer overhead | Use `dpir` or `oidn` instead of `scunet` for faster offline encodes |
| Huge `.bsindex` files next to videos | Missing BestSource cache path | `gen-vpy.py` redirects index files to `~/.cache/bsindex` automatically |

---

## 10. Uninstalling

Extract and run `uninstall.sh.zip` inside `~/.config/mpv/VapourSynth/`:

```bash
unzip -o ~/.config/mpv/VapourSynth/uninstall.sh.zip -d /tmp/vs_uninst
/tmp/vs_uninst/uninstall.sh
rm -rf /tmp/vs_uninst
```

This removes `~/.config/mpv/VapourSynth/`, cleans the `/usr/local/share/nnedi3/nnedi3_weights.bin` symlink (if pointing into the bundle), and removes the `# VapourSynth bundle` block from `~/.zshrc`.

---

## 11. Credits & Model Sources

- **VapourSynth & BestSource** — Fredrik Mellbin
- **Core Plugins** — MVTools (Fizick/Manao), NNEDI3 & TIVTC/VIVTC & Cnr2 (tritical/dubhater), EEDI2/EEDI3m (tritical/HomeOfVapourSynth), Bwdif, AWarpSharp2, DFTTest, FFT3DFilter, HQDn3D, zimg (Sekrit-twc), `havsfunc` / `mvsfunc`
- **JET (Jaded-Encoding-Thaumaturgy)** — `vstools`, `vsrgtools`, `vsexprtools`, `vsmasktools`, `vsdenoise`, `vsdeband`, `vsaa`, `vsdeinterlace`, `vsanalog`
- **GPU / Vulkan Stack** — [vs-placebo / libplacebo](https://github.com/libplacebo/libplacebo) (Niklas Haas), [MoltenVK](https://github.com/KhronosGroup/MoltenVK)
- **ArtCNN Models & Shaders** — [Artoriuz/ArtCNN](https://github.com/Artoriuz/ArtCNN) (ONNX repack via [vs-mlrt `artcnn_v8`](https://github.com/AmusementClub/vs-mlrt/releases/tag/external-models))
- **AnimeJaNai / SPAN / TemporalFix** — [the-database/mpv-AnimeJaNai](https://github.com/the-database/mpv-AnimeJaNai) & [VideoJaNai](https://github.com/the-database/VideoJaNai)
- **vs-mlrt (RIFE, CUGAN, DPIR, SCUNet, AniToon, OIDN, SAFA)** — [AmusementClub/vs-mlrt Releases](https://github.com/AmusementClub/vs-mlrt/releases) & [`external-models`](https://github.com/AmusementClub/vs-mlrt/releases/tag/external-models)
- **RIFE (Practical-RIFE)** — [hzwer/Practical-RIFE](https://github.com/hzwer/Practical-RIFE)
- **AniToon (`RPLKSR`)** — [Sirosky/Upscale-Hub (AniToon)](https://github.com/Sirosky/Upscale-Hub/releases/tag/AniToon)
- **OIDN Weights** — [RenderKit/oidn-weights](https://github.com/RenderKit/oidn-weights)
- **SCUNet** — [cszn/SCUNet](https://github.com/cszn/SCUNet)
- **DPIR** — [cszn/DPIR](https://github.com/cszn/DPIR)
- **Real-CUGAN** — [bilibili/ailab (Real-CUGAN)](https://github.com/bilibili/ailab/tree/main/Real-CUGAN)
- **NNEDI3 Weights** — [dubhater/vapoursynth-nnedi3](https://github.com/dubhater/vapoursynth-nnedi3)
- **OpenModelDB (Individual Model Browser)** — [openmodeldb.info](https://openmodeldb.info/)
