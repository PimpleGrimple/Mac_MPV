# VapourSynth macOS ARM64 Bundle

A self-contained, portable VapourSynth video processing and restoration environment compiled for Apple Silicon (macOS ARM64). Everything — the VapourSynth engine, Python environment, C++ plugins, Vulkan acceleration stack, AI weights, GLSL shaders, and automation scripts — lives under a single directory (`~/.config/mpv/VapourSynth/`) with no system-level dependencies beyond Homebrew's `ffmpeg` and `mkvtoolnix`.

> [!NOTE]
> **For AI assistants reading this file:** This document is intentionally exhaustive. Every design decision, default value, flag interaction, known gotcha, and internal implementation detail is documented here so you can make accurate edits to any file in this bundle without needing to re-read source code from scratch. Read the [Architecture](#architecture), [Design Decisions & Gotchas](#design-decisions--gotchas), and each tool's section in full before modifying anything.

---

## Table of Contents

1. [Directory Layout](#directory-layout)
2. [Architecture](#architecture)
3. [Environment & Bootstrap](#environment--bootstrap)
4. [Tools Reference](#tools-reference)
   - [vsprocess](#vsprocess--single-file-restoration-pipeline)
   - [vsdetect](#vsdetect--cadence--media-scanner)
   - [Batch Mode (--batch)](#batch-mode----batch)
   - [vstest](#vstest--diagnostic--automated-test-suite)
   - [Shell Aliases & Integration](#shell-aliases--integration)
5. [Python Scripts](#python-scripts)
   - [vsload.py](#vsloadpy)
   - [havsfunc.py / mvsfunc.py](#havsuncpy--mvsfuncpy)
   - [adjust.py](#adjustpy)
   - [vsmlrt.py](#vsmlrtpy-machine-learning-runtimes-for-vapoursynth)
6. [VPY Pipeline Internals](#vpy-pipeline-internals)
7. [Plugins Reference](#plugins-reference)
8. [Shaders](#shaders)
9. [AI Weights](#ai-weights)
10. [Vulkan / MoltenVK Stack](#vulkan--moltenvk-stack)
11. [MPV Integration](#mpv-integration)
12. [Bundle Management](#bundle-management)
    - [collect-bundle.sh](#collect-bundlesh)
    - [setup.sh (generated)](#setupsh-generated)
    - [uninstall.sh.zip](#uninstallshzip)
13. [Design Decisions & Gotchas](#design-decisions--gotchas)
14. [Troubleshooting](#troubleshooting)
15. [Credits](#credits)

---

## Directory Layout

```
~/.config/mpv/VapourSynth/
├── bin/
│   ├── vsprocess          # Main restoration pipeline (bash + python3)
│   ├── vsdetect           # Cadence/media scanner backend (bash + python3)
│   ├── vstest             # Full diagnostic and automated test suite (20 tests)
│   └── vspreview          # Interactive script previewer launcher wrapper
├── lib/
│   ├── libMoltenVK.dylib      # Vulkan-over-Metal driver for Apple Silicon GPU
│   ├── libvapoursynth.dylib   # VapourSynth Core R77 (API R4.2 + R3.6)
│   ├── libvsscript.dylib      # VapourSynth script evaluation library
│   ├── libvulkan.dylib        # Vulkan loader
│   └── libzimg.dylib          # Image resizing & color conversion library
├── plugins/               # VapourSynth C++ plugin dylibs (auto-loaded by vsload.py)
├── presets/               # Standalone reference pipeline scripts (.vpy)
│   ├── restore.vpy        # Modular anime/video restoration preset (Deblock, BM3D, ArtCNN, Deband)
│   └── onnx-restore.vpy   # ONNX/CoreML deep-learning restoration preset
├── scripts/
│   ├── MoltenVK_icd.json  # Vulkan ICD manifest (points to lib/libMoltenVK.dylib)
│   ├── vsload.py          # Plugin loader — imported first in every .vpy
│   ├── vsfilters.py       # High-level modular filter & deep-learning functions
│   ├── havsfunc.py        # Complete monolithic community helpers (QTGMC)
│   ├── mvsfunc.py         # Mawen1250 helper functions
│   ├── adjust.py          # Tweak() — hue/sat/brightness/contrast filter
│   └── vsmlrt.py          # Machine learning runtime wrapper (CoreML/ONNX)
├── models/
│   └── nnedi3/            # Neural network weights for NNEDI3 (13.5 MB)
├── venv/                  # Python virtualenv (managed by setup.sh in the tarball)
├── collect-bundle.sh      # Packages the active install into VSBundle_ARM64.tar.gz
├── uninstall.sh.zip       # Zipped uninstaller (extract and run to remove bundle)
└── README.md              # This file
```

---

## Architecture

The pipeline has three distinct phases: **detection → VPY generation → encode**.

```
Input file
    │
    ▼
vsdetect                    ← ffprobe + ffmpeg idet scan
    │  pipe-delimited string: WIDTH|HEIGHT|CODEC|FPS_R|FPS_FLOAT|FO|SAR|DURATION|
    │                         STATUS|DETECTED_FO|I_RATIO|P_RATIO|REP_RATIO
    ▼
vsprocess (bash)            ← parses flags, computes output dimensions, writes .vpy
    │  generates a self-contained Python script (.vpy)
    ▼
vspipe → pipe (y4m) ────────────────────────────────────┐
    │                                                    │
    │  VapourSynth frame server:                        │
    │    vsload.py (loads all plugins)                  │
    │    BestSource (frame-accurate read)               │
    │    Trim (if --start/--end)                        │
    │    Deinterlace mode (QTGMC/VIVTC/Bwdif)          │
    │    Crop (if --crop)                               │
    │    Chroma shift (if --chroma-shift)               │
    │    Cnr2 (if --cnr)                                │
    │    HQDn3D or DFTTest (if --denoise/--denoise-strong)
    │    Masked Deband via vszip (if --deband)          │
    │    AI Model Upscale / Denoise via vsmlrt (if --model)
    │    Spline36 resize to final dimensions            │
    │    Resize / fmtc → YUV420P10 + dither             │
    │    set_output()                                    │
    │                                                    ▼
    └──────────────────────────────────────── ffmpeg (encode to MKV)
                                                    │
                                            [Mode 3 only]
                                                     ▼
                                            mkvmerge (embed corrected VFR timecodes)
```

For **Mode 3 (Archival VFR Bob)**, vsprocess runs two vspipe passes:
- **Pass 1** — writes a minimal `.vpy` that runs `TFM` + `TDecimate(mode=4)` and pipes through vspipe to generate `_matches.txt` and `_metrics.txt` files on disk.
- **Pass 2** — the main `.vpy` reads those files back. Inside the VPY (before `set_output`): runs `TFM(input=...)` + `TDecimate(mode=5, mkvOut=...)`, scans every output frame with `get_frame()` to collect `_Combed` flags (while `tc_file` is written as a side effect), corrects the `tc_file` in-place (combed frame durations split in half), then bobs with `QTGMC(FPSDivisor=1)` and builds the final clip via `std.Splice` — progressive frames appear once at their original timecode, combed frames appear as two bob fields each at half duration. mkvmerge applies the already-correct `tc_file`.

---

## Environment & Bootstrap

`vsprocess` sets the following environment variables at startup, before anything else runs:

| Variable | Value | Purpose |
|---|---|---|
| `XDG_CACHE_HOME` | `$HOME/.cache` | Redirects BestSource's seek-index files away from home dir |
| `PYTHON` | `$BUNDLE/venv/bin/python3` | The venv interpreter used for all inline Python |
| `VK_ICD_FILENAMES` | `$BUNDLE/scripts/MoltenVK_icd.json` | Vulkan ICD manifest (required for vs-placebo shader pass) |
| `VK_LOADER_ENABLE_PORTABILITY` | `1` | Required for MoltenVK portability extensions |
| `VK_DRIVER_FILES` | same as `VK_ICD_FILENAMES` | Belt-and-suspenders for some Vulkan loader versions |
| `NNEDI3_WEIGHTS` | `$BUNDLE/weights/nnedi3_weights.bin` | Env hint (the plugin itself reads `/usr/local/share/nnedi3/…`) |
| `PYTHONPATH` | `$BUNDLE/scripts` | Makes `import vsload`, `import havsfunc` etc. work in .vpy files |
| `MVK_CONFIG_LOG_LEVEL` | `0` (3 in `--debug`) | Suppresses MoltenVK console spam |

The bundle manages `DYLD_LIBRARY_PATH` by prepending the Python package path and `$BUNDLE/lib` so that VapourSynth Core R79, the Python ABI bindings, and all bundled libraries load consistently without system installation.

**`~/.zshrc` additions** (written by `setup.sh`):
```zsh
# VapourSynth bundle
export VK_ICD_FILENAMES="$HOME/.config/mpv/VapourSynth/scripts/MoltenVK_icd.json"
export NNEDI3_WEIGHTS="$HOME/.config/mpv/VapourSynth/weights/nnedi3_weights.bin"
export DYLD_LIBRARY_PATH="$HOME/.config/mpv/VapourSynth/lib:$DYLD_LIBRARY_PATH"
export PATH="$HOME/.config/mpv/VapourSynth/bin:$PATH"
export PYTHONPATH="$HOME/.config/mpv/VapourSynth/scripts"
alias vspipe="$HOME/.config/mpv/VapourSynth/venv/bin/vspipe"
alias vspreview="$HOME/.config/mpv/VapourSynth/venv/bin/vspreview"
```

---

## Tools Reference

### `vsprocess` — Single-File Restoration Pipeline

**Location:** `bin/vsprocess` (~1130 lines, bash)

The central command for everything. Calling `vsprocess input.mkv` runs the full pipeline: detection → VPY generation → vspipe verification → encode.

#### Invocation

```bash
vsprocess input.mkv [output.mkv] [options]
vsprocess --batch PATH [PATH...] [batch-options] [vsprocess-options...]
vsprocess --help
```

If `output.mkv` is omitted, the output is written alongside the source as `<input_base>_vsprocessed.mkv`. If `--output-dir DIR` is set, it's written there instead.

#### Run Modes

| Flag | Behaviour |
|---|---|
| *(no flag, output given)* | Full encode to output file |
| `--mpv` | Pipes vspipe output live into mpv for preview; after closing, prompts `[Enter=exit / e=encode / s=change settings]` |
| `--test` | Encodes frames 1000–1150 only → `<output_base>_test.mkv` |
| `--dry-run` | Writes `.vpy` and prints the full ffmpeg command, does not encode |
| `--info` | Runs vsdetect, prints resolution/fps/mode, exits (no VPY generated) |
| `--batch` | Batch/queue mode; see [Batch Mode](#batch-mode----batch) |

#### Deinterlace Modes

Modes are either auto-detected by vsdetect or forced with a flag. Auto-detection is skipped (fast path) when any force flag is passed.

| Mode | Flag | Output FPS | Method | When to use |
|---|---|---|---|---|
| **0** | `--progressive` | source fps | No deinterlacing | Already progressive content |
| **1** | `--ivtc` | 23.976 | `VFM` + `VDecimate` (VIVTC) | Hard telecine (3:2 pulldown), recovers original 24p frames |
| **2** | `--interlaced` / `--bob` | 59.94 | `QTGMC(FPSDivisor=1)` | Fully interlaced content; produces fluid 60p |
| **3** | `--vfr` | 23.976 / 29.97 / 59.94 | 2-pass TIVTC (`TFM` + `TDecimate mode=5`) + in-VPY scan + `std.Splice` + mkvmerge | Mixed telecine-dominant sources; film frames at 23.976fps, clean NTSC at 29.97fps, combed transitions bobbed to 59.94fps (no duplicate frames) |
| **4** | `--hybrid` | 59.94 CFR | `VFM` field-match + `QTGMC FPSDivisor=1` (or Bwdif) + `std.Interleave` for progressive doubling | Mixed progressive/interlaced; progressive frames are duplicated to 59.94fps CFR so FrameEval can select at 60p — combed frames get distinct bob fields, progressive frames get cheap duplicate pairs |
| **5** | `--bwdif` | 59.94 | `Bwdif(field=2/3)` | Fast spatial-only bob; use when QTGMC is unavailable or too slow |

> [!IMPORTANT]
> **Mode 3 (VFR) requires `libtivtc.dylib`** (dubhater's TIVTC port). VIVTC (`libvivtc.dylib`) cannot generate VFR timecodes. If TIVTC is missing, vsprocess raises a `RuntimeError` with a clear message.

> [!NOTE]
> **Auto-detection logic** (vsdetect, SD content only): HD content (>720px wide or >576px tall) is treated as progressive unless ffprobe reports an interlaced `field_order`. For SD, a 3-point idet scan samples frames at 10%, 50%, and 80% of duration, then classifies based on interlace ratio, progressive ratio, repeated-fields ratio, and a NTSC mpeg2 codec heuristic. Auto-detection maps to: `telecine→Mode 1`, `interlaced→Mode 2`, `mix_telecine→Mode 3`, `mix_interlaced/mix→Mode 4`, else `Mode 0`. See [vsdetect](#vsdetect--cadence--media-scanner) for thresholds.

#### Processing Options

| Flag | Default | Description |
|---|---|---|
| `--start TIME` | `0` | Start time; accepts seconds (`120`) or `HH:MM:SS` |
| `--end TIME` | `0` (= EOF) | End time (absolute, not relative) |
| `--duration TIME` | `0` | Process N seconds from `--start`; sets `end = start + duration` |
| `--output-dir DIR` | *(source dir)* | Write output and all temp files to DIR |
| `--crop L:R:T:B` | *(none)* | Crop pixels; values are rounded down to even numbers automatically |
| `--model NAME` | *(none)* | Native AI model super-resolution/restoration via `vsmlrt` CoreML: `artcnn` (ArtCNN C4F32 2x), `realesrgan` (AnimeJanai/Ani4K), `cugan`, `dpir`, `scunet`, or `none`. Runs on Apple Neural Engine & GPU. |
| `--deband` | *(off)* | High-precision debanding via `core.vszip.Deband` protected by a `core.std.Prewitt` detail mask to preserve edges and textures. |
| `--upscale-N` | `1` | Output resolution multiplier (e.g. `--upscale-2`). |
| `--chroma-shift` | *(off)* | Applies `-0.5px` horizontal chroma realignment via `Bicubic(src_left=-0.5, chromaloc_in_s='left', chromaloc_s='left')`. Corrects the common analog/DVD horizontal chroma offset. Applied post-deinterlace. |
| `--cnr` | *(off)* | `Cnr2(mode='oxx', un=15, um=25, vn=15, vm=25)` — temporal chroma noise reduction. Applied post-deinterlace, post-crop. |
| `--denoise` | *(off)* | `DFTTest(sigma=16.0, tbsize=1)` — frequency-domain Wiener filter. High quality denoising, noticeably slower than realtime. Applied post-cnr, pre-shader. |
| `--bwdif` | *(off)* | When used with `--hybrid`: replaces QTGMC with Bwdif as the bob method inside Mode 4 (same 59.94fps CFR output, same Interleave progressive doubling, faster). As a standalone flag: forces Mode 5 (pure spatial Bwdif 60p). |
| `--nnedi3fix` | *(off)* | Sets `QTGMC(TR0=0, TR1=0, TR2=0)` — disables all temporal motion estimation. Eliminates character outline ghosting/smearing on cel animation. |

#### NNEDI3 Tweaks

These tune QTGMC's internal edge-directed interpolation (used for field reconstruction during deinterlacing). Defaults are good for most sources.

| Flag | Default | Range | Effect |
|---|---|---|---|
| `--nnsize N` | `5` | 0–6 | Neighbourhood window size for NNEDI3. Larger = slower + slightly sharper |
| `--nneurons N` | `2` | 0–4 | Network complexity. Larger = slower + more accurate |
| `--ediqual N` | `1` | 1–2 | Quality mode. `2` is higher quality, noticeably slower |

> [!TIP]
> `--nnedi3fix` internally forces `NNSize=0, NNeurons=0` on top of disabling temporal references, giving the fastest possible QTGMC pass for animation. You don't need to also pass `--nnsize 0` when using `--nnedi3fix`.

#### Encode Options

| Flag | Default | Description |
|---|---|---|
| `--encoder NAME` | `libsvtav1` | Software: `libsvtav1`, `libx264`, `libx265`, `prores_ks`. VideoToolbox (GPU): `h264_vt`, `hevc_vt`, `prores_vt` |
| `--crf N` | `12` | Quality value. For VideoToolbox, CRF is auto-mapped to its 1–100 quality scale: `quality = 85 - (CRF * 2)`, clamped to 10–100 |
| `--preset NAME/NUM` | `4` | Encoder preset. For SVT-AV1, `0`=slowest/best, `13`=fastest |
| `--10bit` / `--8bit` | `--10bit` | Bit depth. HEVC VideoToolbox supports 10-bit; ProRes always outputs `yuv422p10le`; H.264 10-bit forces `high10` profile |
| `--enc-args "..."` | *(none)* | Raw extra arguments appended to the ffmpeg encoder string |
| `--debug` | *(off)* | Enables `set -x`, sets `MVK_CONFIG_LOG_LEVEL=3`, tees all output to `vsprocess_debug.log` |
| `--keep-temp` | *(off)* | Keeps `_matches.txt`, `_metrics.txt`, `_timecodes.txt` after successful VFR run |

#### Internal Pipeline Order (VPY)

The generated `.vpy` always runs filters in this order:

1. **Source** — `BestSource(cachepath=~/.cache/bsindex)`, fallback to `ffms2.Source`
2. **Trim** — `clip[sf:ef]` if `--start` / `--end` specified
3. **Deinterlace** — Mode 0–6 (see table above)
4. **Crop** — `std.Crop` if `--crop`
5. **Chroma shift** — `resize.Bicubic(src_left=-0.5)` if `--chroma-shift` (skipped for Mode 0)
6. **Cnr2** — if `--cnr`
7. **Denoise** — `dfttest` if `--denoise`
8. **Deband** — `core.vszip.Deband` + `core.std.Prewitt` edge-protection mask if `--deband`
9. **AI Model** — Native Apple Silicon CoreML inference via `vsmlrt` (`ArtCNN`, `RealESRGAN`, `CUGAN`, etc.) if `--model`
10. **Final resize & dither** — `resize.Spline36(→ fw × fh, YUV420P10, dither_type='error_diffusion')`
11. **SAR reset** — `SetFrameProp(_SARNum=1, _SARDen=1)` — sets square pixels for encoder
12. **`set_output()`**

#### Stdout Redirect Trick

VapourSynth's frame server communicates with vspipe exclusively via stdout. The generated `.vpy` immediately redirects stdout to stderr (`os.dup2(2, 1)`) so that any `print()` calls in the script appear as status messages rather than corrupting the y4m stream. At the very end, before `set_output()`, it restores stdout (`os.dup2(orig_stdout_fd, 1)`).

#### RAM Cache Tuning

The VPY queries `os.sysconf('SC_PAGE_SIZE') * os.sysconf('SC_PHYS_PAGES')` to detect total RAM and sets `core.max_cache_size` accordingly:

| System RAM | Cache allocated |
|---|---|
| ≤ 8.5 GB | 5632 MB (5.5 GB) |
| ≤ 16.5 GB | 11264 MB (11 GB) |
| > 16.5 GB | `(total_gb - 4) * 1024` MB |
| Minimum | 4096 MB |

---

### `vsdetect` — Cadence & Media Scanner

**Location:** `bin/vsdetect` (bash + inline python3)

Used internally by vsprocess, but also callable directly for scripting.

#### Usage

```bash
vsdetect input.mkv [--fast] [--json]
```

#### Output Formats

**Default (pipe-delimited):**
```
WIDTH|HEIGHT|CODEC|FPS_R|FPS_FLOAT|FIELD_ORDER|SAR|DURATION|STATUS|DETECTED_FO|I_RATIO|P_RATIO|REP_RATIO
```

**`--json`:**
```json
{
  "width": 720, "height": 480, "codec": "mpeg2video",
  "fps_r": "30000/1001", "fps": 29.970,
  "field_order": "tb", "sar": "8:9", "duration": 1440.0,
  "status": "telecine", "detected_fo": "tff",
  "i_ratio": 0.612, "p_ratio": 0.251, "rep_ratio": 0.087
}
```

#### `--fast` Flag

Skips the entire idet scan. Returns `status=unknown` and zeroed ratios. Used by vsprocess when a mode override is given on the command line (since auto-detection result would be discarded anyway).

#### Detection Pipeline

1. **ffprobe** — extracts width, height, codec, `r_frame_rate`, `avg_frame_rate`, `field_order`, SAR, duration.
2. **HD short-circuit** — if width > 720 or height > 576:
   - If `field_order` ∈ `{tt, tb, bt, bb}` → emit `status=interlaced` (trust ffprobe metadata for 1080i captures)
   - Otherwise → emit `status=progressive` (skip idet entirely)
3. **Soft telecine check** — if `r_fps ≈ 29.97` AND `avg_fps ≈ 23.976` → emit `status=telecine` (pulldown is timing-only, not field-level; VIVTC can handle it with no scan needed)
4. **3-point idet scan** — runs ffmpeg's `idet` filter at 10%, 50%, 80% of duration (150 frames each). For short files, only samples from the start.
5. **Aggregation** — sums TFF, BFF, progressive, undetermined counts across all samples. Computes:
   - `i_ratio = (tff + bff) / total`
   - `p_ratio = progressive / total`
   - `rep_ratio = (rep_top + rep_bot) / rep_total` (repeated fields — telecine signature)
6. **Classification** — decision tree with these thresholds:

| Constant | Value | Meaning |
|---|---|---|
| `DECISIVE_I` | 0.85 | ≥85% interlaced → call it interlaced/telecine without checking variance |
| `TELECINE_T` | 0.20 | Minimum interlace ratio to consider mixed-telecine |
| `INTERLACED_T` | 0.20 | Minimum interlace ratio for interlaced classification |
| `REP_TELECINE_MIN` | 0.04 | Minimum rep_ratio to trust TFM for VFR timecodes |
| `MIXED_VARIANCE_T` | 0.35 | i_ratio spread across samples to flag as genuinely mixed |
| `PROG_BIAS` | 0.55 | ≥55% progressive with no strong interlace → progressive |

Decision order:
1. If `i_ratio ≥ DECISIVE_I` and `p_ratio ≤ 0.10` → `interlaced` or `telecine` (NTSC mpeg2 + rep_ratio check)
2. If variance between samples `≥ MIXED_VARIANCE_T` → `mix_telecine` or `mix_interlaced`
3. NTSC mpeg2 specific ratio check
4. Ratio thresholds: `mix_telecine`, `mix_interlaced`, `interlaced`, `progressive`
5. If still `None` after all checks → `unknown`

7. **Field-order fallback** — if `status=unknown`, uses ffprobe's `field_order` container metadata to upgrade to `progressive` or `interlaced`.

---

### Batch Mode — `--batch`

All queue and folder batch processing functionality is embedded directly inside `vsprocess` via the `--batch` flag.

#### Usage

```bash
vsprocess --batch PATH [PATH...] [batch-options] [-- vsprocess-options...]
vsprocess --batch --help
```

#### Batch-Specific Options

| Flag | Default | Description |
|---|---|---|
| `--recursive` | *(off)* | Recurse into subdirectories when scanning a folder |
| `--min-duration SEC` / `--minlength` | `120` | Skip MakeMKV-ripped titles shorter than this duration |
| `--rip-out DIR` | `<dvd_folder>_ripped/` | Output directory for MakeMKV rips |
| `--dry-run` | *(off)* | Show queue and rip commands, don't execute |
| `--continue-on-error` | *(off)* | Continue processing remaining files if one fails |
| `--confirm` | *(off)* | Review each file's vsdetect result and optionally override mode before processing |
| `--keep-vpy` | *(off)* | Don't clean up each file's `.vpy` after successful encode |

Any unrecognized flags are forwarded to vsprocess for every file in the queue. Use `--` to explicitly separate batch flags from vsprocess flags:
```bash
vsprocess --batch ~/rips --recursive -- --crf 15 --nnedi3fix --upscale-2
```

#### Path Types

- **Video file** → queued directly
- **Plain folder** → scanned for video files (`mkv mp4 m2ts vob ts avi mov`); use `--recursive` to descend
- **DVD folder** (contains `VIDEO_TS/` or `.IFO` files) → ripped via `makemkvcon` first, resulting `.mkv` titles queued

#### `--confirm` Mode

For each file, runs `vsprocess --info` to show detected mode, then prompts:
- **Enter** → accept auto-detected mode
- **`ivtc` / `interlaced` / `progressive` / `hybrid` / `vfr` / `bwdif`** → override mode for this file
- **`s`** → skip this file entirely
- Then optionally type per-file vsprocess arguments that replace the global forwarded args for just that file

---

### `vstest` — Diagnostic & Automated Test Suite

**Location:** `bin/vstest` (~230 lines, bash)

A self-contained test harness and environment validator that tests 11 environment prerequisites and executes 9 live synthetic video encoding tests across all major deinterlacing, denoising, and VFR modes.

#### Invocation

```bash
vstest
# or directly:
~/.config/mpv/VapourSynth/bin/vstest
```

See [Troubleshooting](#troubleshooting) for a complete breakdown of all 20 diagnostic checks.

---

### Shell Aliases & Integration

The bundle installer configures the following environment aliases in `~/.zshrc` to make day-to-day command-line usage seamless:

- **`vspipe`** (`~/.config/mpv/VapourSynth/venv/bin/vspipe`): Direct access to VapourSynth's native CLI frame server for custom scripts and piping.
- **`vspreview`** (`~/.config/mpv/VapourSynth/venv/bin/vspreview`): Launches the Qt-based VapourSynth script previewer and comparator tool.



---

## Python Scripts

### `vsload.py`

**Location:** `scripts/vsload.py`

Must be the **first import** in every `.vpy` file. Does three things:

1. Resolves `BUNDLE` as two directories up from its own path (so it works whether installed or referenced from a tarball).
2. Sets `NNEDI3_WEIGHTS` env var as a hint (note: the nnedi3 plugin ignores this env var and reads `/usr/local/share/nnedi3/nnedi3_weights.bin` directly — see [Gotchas](#design-decisions--gotchas)).
3. **Loads all `.dylib` files in `plugins/`** via `core.std.LoadPlugin()`, sorted alphabetically. Load errors are silently swallowed per-plugin (some plugins conflict or are order-sensitive). If zero plugins load successfully, prints a warning to stderr.

```python
import vsload       # loads all 56 plugins
import vapoursynth as vs
core = vs.core
```

### `havsfunc.py` / `mvsfunc.py`

Large community-maintained function libraries. The most important function used by vsprocess is:

**`havsfunc.QTGMC(clip, ...)`** — High-quality motion-compensated deinterlacing using MVTools + NNEDI3. Key parameters vsprocess uses:

| Parameter | Value | Effect |
|---|---|---|
| `Preset` | `'Slower'` | Balances quality vs. speed; uses 3 motion vectors |
| `TFF` | `True/False` | Field order (Top Field First / Bottom Field First) |
| `EdiMode` | `'nnedi3'` | Edge-directed interpolator for field reconstruction |
| `NNSize` | `0–6` | NNEDI3 window size (via `--nnsize`) |
| `NNeurons` | `0–4` | NNEDI3 network size (via `--nneurons`) |
| `EdiQual` | `1–2` | NNEDI3 quality (via `--ediqual`) |
| `Sharpness` | `0` | Always 0 — no additional sharpening applied |
| `FPSDivisor` | `1` (Modes 2, 3, 4) | `1` = output at 2× input fps (60p bob). All deinterlacing modes now produce 60p QTGMC output; timecode files and Splice handle display-rate reduction for VFR. |
| `SourceMatch` | `0` | Default — disables re-match (faster, still high quality) |
| `TR0=TR1=TR2=0` | *(nnedi3fix)* | Disables all temporal motion estimation |

### `vsfilters.py` (High-Performance Modular Filters)

**Location:** `scripts/vsfilters.py`

High-performance, modular filter and deep-learning library for Apple Silicon. Provides clean, unified Python functions with sensible defaults so `.vpy` scripts don't require repetitive boilerplate:

```python
import vsfilters as vf

# Deband with edge and line-art preservation
clip = vf.deband(clip, thr=4.0, protect_edges=True)

# Apple Neural Engine / GPU super-resolution via CoreML
clip = vf.upscale_artcnn(clip, model="C4F32", scale=2)

# Subtle anti-banding grain
clip = vf.add_grain(clip, strength=0.25)

# A/B compare helper for VSPreview (switch with keys 1, 2, 3)
vf.preview_compare(orig_clip, filtered_clip)

# Per-scene override: replace specific frames with a heavy filter
alt_deband = vf.deband(clip, thr=6.0, protect_edges=True)
clip = vf.rf(clip, alt_deband, [(5000, 5500), 8000])  # or string format: "[5000 5500] 8000"
```

Available functions:
- `vf.deband(clip, range=16, thr=4.0, protect_edges=True, mask_thr=12000, grain=0.0)`
- `vf.detail_mask(clip, thr=12000, planes=0)`
- `vf.upscale_artcnn(clip, model="C4F32", scale=2)`
- `vf.upscale_realesrgan(clip, model="animejanai")`
- `vf.denoise_scunet(clip, strength=25)`
- `vf.denoise_dpir(clip, strength=10.0)`
- `vf.deinterlace_bob(clip, tff=True)`
- `vf.ivtc(clip, tff=True)`
- `vf.add_grain(clip, strength=0.25, luma_only=True)`
- `vf.replace_frames(base, fix, ranges)` / `vf.rf(base, fix, ranges)` — Replaces specified frames/ranges in `base` with `fix`. Accepts `[(start, end), frame]`, `(start, end)`, or string `"[start end] frame"`. Powered by native `vstools.replace_ranges`.
- `vf.preview_compare(source, processed, mask=None)`

### `adjust.py`

Provides `Tweak(clip, hue, sat, bright, cont, coring=True)` — a VapourSynth-native hue/saturation/brightness/contrast filter. Not used in the default pipeline but available for manual `.vpy` scripts. Handles both integer and float sample types, and both YUV and GRAY color families. Not exposed via any vsprocess flag.

### `vsmlrt.py` (Machine Learning Runtimes for VapourSynth)

**Location:** `scripts/vsmlrt.py` (v3.23.2)

Provides unified Python wrappers for deep learning super-resolution, restoration, and frame interpolation models directly in VapourSynth pipelines. Powered by `core.ort` (`libvsort.dylib`) and `core.ncnn` (`libvsncnn.dylib`).

#### Supported Apple Silicon Backends

- **`Backend.ORT_COREML()`** *(Recommended)*: Utilizes ONNX Runtime with Apple's CoreML Execution Provider, targeting the **Apple Neural Engine (ANE)** and Apple Silicon GPU. Achieves ~10–15 ms/frame (~70–130+ FPS) on anime upscaling models.
- **`Backend.NCNN_VK()`**: Utilizes NCNN with Vulkan / MoltenVK targeting the Apple Silicon GPU.
- **`Backend.ORT_CPU()`**: Fallback CPU execution via ONNX Runtime.

#### Bundled Models (`models/RealESRGANv2/`)

- `animejanaiV3_HD_L1`, `animejanaiV3_HD_L2`, `animejanaiV3_HD_L3`
- `Ani4Kv2_G6i2_Compact`, `Ani4Kv2_G6i2_UltraCompact`
- `animejanaiV2L1`, `animejanaiV2L2`, `animejanaiV2L3`

#### Example Usage

```python
import os, sys
sys.path.insert(0, os.path.expanduser('~/.config/mpv/VapourSynth/scripts'))
import vsload
import vapoursynth as vs
from vsmlrt import RealESRGAN, RealESRGANModel, Backend

core = vs.core
# Input clip in RGBS float format
clip = core.bs.VideoSource('input.mkv')
clip_rgb = core.resize.Bicubic(clip, format=vs.RGBS, matrix_in_s='709')

# 2× Upscale with animejanaiV3 via CoreML / Apple Neural Engine
upscaled = RealESRGAN(
    clip_rgb,
    model=RealESRGANModel.animejanaiV3_HD_L1,
    backend=Backend.ORT_COREML()
)

# Convert back to YUV420P10 for encoding
out = core.resize.Bicubic(upscaled, format=vs.YUV420P10, matrix_s='709')
out.set_output()
```

---

## VPY Pipeline Internals

Generated `.vpy` files are ephemeral — they are written by vsprocess's inline Python heredoc, used by vspipe, then deleted on successful completion (unless `--dry-run` or `KEEP_VPY=1`). On failure or interrupt, the cleanup trap also removes them.

A typical generated `.vpy` looks like:

```python
import sys, os, functools
orig_stdout_fd = os.dup(1)
os.dup2(2, 1)                               # redirect stdout → stderr (protect y4m stream)
print = functools.partial(print, file=sys.stderr, flush=True)

BUNDLE = os.path.expanduser('~/.config/mpv/VapourSynth')
sys.path.insert(0, os.path.join(BUNDLE, 'scripts'))
import vsload                               # loads all plugins
import vapoursynth as vs
import havsfunc as haf
core = vs.core
core.max_cache_size = 11264                 # auto-tuned to RAM

SRC = '/path/to/input.mkv'
clip = core.bs.VideoSource(SRC, cachepath=os.path.expanduser('~/.cache/bsindex'))
# ... trim, deinterlace, crop, chroma, cnr, denoise, resize, shader, dither ...
os.dup2(orig_stdout_fd, 1)                 # restore stdout for y4m output
os.close(orig_stdout_fd)
clip.set_output()
```

---

## Plugins Reference

All 58 plugins in `plugins/` are loaded at startup by `vsload.py`. Here is what each one provides:

### Source / IO
| Plugin | Namespace | Description |
|---|---|---|
| `bestsource.dylib` | `core.bs` | Frame-accurate video reader using FFmpeg seek tables. Creates index cache at `~/.cache/bsindex/`. Primary source for all pipeline inputs. |

### Deinterlacing & Field Handling
| Plugin | Namespace | Description |
|---|---|---|
| `libnnedi3.dylib` | `core.nnedi3` | Neural network edge-directed interpolation. Core engine inside QTGMC for field reconstruction. Requires weights at `/usr/local/share/nnedi3/nnedi3_weights.bin`. |
| `libeedi2.dylib` | `core.eedi2` | Older edge-directed interpolation (EEDI2). Alternative to nnedi3 in QTGMC. |
| `libeedi3m.dylib` | `core.eedi3m` | EEDI3 — improved edge-directed interpolation. |
| `libmvtools.dylib` | `core.mv` | Motion estimation and compensation. Core MVTools dependency for QTGMC's temporal references. |
| `libbwdif.dylib` | `core.bwdif` | Spatial-temporal bob deinterlacing. Mode 5 (pure Bwdif 60p) and `--hybrid --bwdif` (Mode 4 combed-frame step). `field=2` = BFF, `field=3` = TFF. |
| `libtivtc.dylib` | `core.tivtc` | TIVTC: `TFM` (field matching) + `TDecimate` (decimation). Required for Mode 3 (VFR Bob). Cannot be substituted by VIVTC for VFR timecodes. |
| `libvivtc.dylib` | `core.vivtc` | VIVTC: `VFM` + `VDecimate`. Used in Mode 1 (IVTC) and Mode 4 (hybrid field-match). Simpler than TIVTC, no 2-pass VFR support. |
| `libfieldhint.dylib` | `core.fh` | Manual field order hints for corrupt sources. |
| `libtcomb.dylib` | `core.tcomb` | Comb artifact detection and removal. |
| `libsangnom.dylib` | `core.sangnom` | Edge-preserving single-field interpolation. Alternative deinterlacer. |

### Denoising & Frequency Domain
| Plugin | Namespace | Description |
|---|---|---|
| `libdfttest.dylib` | `core.dfttest` | 2D/3D DFT (frequency-domain) denoiser. High quality, computationally expensive. Used by `--denoise` (`sigma=16.0, tbsize=1`). |
| `libfft3dfilter.dylib` | `core.fft3dfilter` | 3D FFT denoiser. Alternative to dfttest. |
| `libhqdn3d.dylib` | `core.hqdn3d` | Fast spatial+temporal denoiser. |
| `libdegrainmedian.dylib` | `core.dgm` | Median-based grain reduction. |
| `libfrfun7.dylib` | `core.frfun7` | Frequency-domain noise reduction. |
| `libminideen.dylib` | `core.minideen` | Lightweight denoiser. |
| `libzsmooth.dylib` | `core.zsmooth` | Spatial/temporal smoothing. |
| `libfluxsmooth.dylib` | `core.flux` | Temporal frame averaging smoother. |
| `libtemporalmedian.dylib` | `core.tmedian` | Temporal median filter. |
| `libttempsmooth.dylib` | `core.ttmpsm` | True temporal smoother (motion-aware). |
| `libdctfilter.dylib` | `core.dctf` | DCT-based filter. |

### Chroma & Color
| Plugin | Namespace | Description |
|---|---|---|
| `libcnr2.dylib` | `core.cnr2` | Chroma noise reduction. Used by `--cnr` with `mode='oxx', un=15, um=25, vn=15, vm=25`. |
| `libcurve.dylib` | `core.curve` | Curves/levels adjustment. |
| `liblcms2.2.dylib` | *(helper)* | Little CMS 2 — ICC color profile transformation library. |
| `libdovi.3.3.2.dylib` | `core.dovi` | Dolby Vision metadata parsing and processing. |
| `libtonemap.dylib` | `core.tonemap` | HDR-to-SDR tone mapping. |
| `vscube.dylib` | `core.cube` | 3D LUT (.cube file) application. |
| `libbilateral.dylib` | `core.bilateral` | Bilateral filter (edge-preserving smooth). |
| `libtbilateral.dylib` | `core.tbilateral` | True bilateral filter. |

### Sharpening & Edge
| Plugin | Namespace | Description |
|---|---|---|
| `libawarpsharp2.dylib` | `core.awarp` | Warp-based edge sharpening. |
| `libcas.dylib` | `core.cas` | Contrast Adaptive Sharpening (AMD CAS). |
| `libtcanny.dylib` | `core.tcanny` | Canny edge detection — used for masking. |
| `libtedgemask.dylib` | `core.tedm` | Edge mask generation. |
| `libssiq.dylib` | `core.ssiq` | Super-sampling image quality filter. |

### Analog / Broadcast Artifact Removal
| Plugin | Namespace | Description |
|---|---|---|
| `libdecross.dylib` | `core.decross` | Cross-colour artifact (dot-crawl adjacent) removal. |
| `libdedot.dylib` | `core.dedot` | Dot-crawl removal from composite video sources. |
| `libdeblock.dylib` | `core.deblock` | Block artifact reduction (H.264/MPEG blocking). |
| `libctmf.dylib` | `core.ctmf` | Constant-time median filter. Useful for analog noise. |

### Borders & Geometry
| Plugin | Namespace | Description |
|---|---|---|
| `libfillborders.dylib` | `core.fb` | Fill border pixels (replicate, mirror, or fixed value). |

### Grain & Noise Generation
| Plugin | Namespace | Description |
|---|---|---|
| `libadaptivegrain_rs.dylib` | `core.adg` | Adaptive grain addition (luma-masked). |
| `libaddgrain.dylib` | `core.grain` | Simple grain addition. |
| `libaddnoise.dylib` | `core.noise` | Noise generation. |
| `libnoisegen.dylib` | `core.noisegen` | Procedural noise. |

### Format & Conversion
| Plugin | Namespace | Description |
|---|---|---|
| `libfmtconv.dylib` | `core.fmtc` | High-precision format conversion and resampling. |
| `libvszip.dylib` | `core.vszip` | ZIP/compression utilities for VapourSynth. |

### Motion & Analysis
| Plugin | Namespace | Description |
|---|---|---|
| `libmotionmask.dylib` | `core.mm` | Motion-based masking. |
| `libmsmoosh.dylib` | `core.msm` | Motion-based smoothing. |

### Misc / Utility
| Plugin | Namespace | Description |
|---|---|---|
| `libmiscfilters.dylib` | `core.misc` | Various small filters (SCDetect, AverageFrames, etc.). |
| `libhistogram.dylib` | `core.hist` | Waveform/histogram overlay (debugging). |
| `libcolorbars.dylib` | `core.colorbars` | SMPTE color bar source (testing). |
| `libqrcodesource.dylib` | `core.qr` | QR code source (testing). |

### Machine Learning & Neural Network Inference (vs-mlrt)
| Plugin | Namespace | Description |
|---|---|---|
| `libvsort.dylib` | `core.ort` | ONNX Runtime plugin compiled for Apple Silicon with CoreML execution provider (`provider="COREML"`). Drives `vsmlrt.py` with native Apple Neural Engine (ANE) / GPU acceleration. |
| `libvsncnn.dylib` | `core.ncnn` | NCNN neural network plugin compiled with Vulkan / MoltenVK support. Drives `vsmlrt.py` with `Backend.NCNN_VK()`. |

### Archived Shaders & Placebo
The old experimental GLSL shader pipeline (`libvs_placebo.dylib`, `libplacebo.360.dylib`, `libshaderc_shared.1.dylib`, `libvulkan.1.4.341.dylib`) has been cleanly archived to `archive/VS/placebo/`. Running GLSL shaders via Vulkan-over-Metal inside VapourSynth caused frequent multi-instance Vulkan context collisions. It has been superseded by native Apple Silicon CoreML execution via `vsmlrt` / `vsfilters.py`, which is 3–5× faster, crash-free, and directly harnesses the Apple Neural Engine.

---

## AI Models & Neural Network Super-Resolution

Deep learning models are executed natively through `vsmlrt` using the **CoreML** backend on Apple Silicon:

### Supported Model Families

1. **ArtCNN (`ArtCNN_C4F32`, `ArtCNN_C4F16`, `ArtCNN_R4F32`)**
   - **Architecture:** Compact, high-precision convolutional neural network for 2× super-resolution.
   - **Features:** Outstanding line-art preservation and ringing removal for anime and animation.
   - **Usage:** In `vsprocess` with `--model=artcnn` or in Python via `vf.upscale_artcnn(clip, model="C4F32")`.

2. **Real-ESRGAN / AnimeJanai (`animejanaiV2L1`, `Ani4Kv2_Compact`)**
   - **Architecture:** Compact ESRGAN models tuned specifically for modern and vintage animation.
   - **Usage:** In `vsprocess` with `--model=realesrgan` or in Python via `vf.upscale_realesrgan(clip)`.

3. **CUGAN / SCUNet / DPIR**
   - **Architecture:** State-of-the-art restoration, artifact removal, and frequency denoising networks.
   - **Usage:** In `vsprocess` via `--model=cugan`, `--model=dpir`, or `--model=scunet`.

---

## AI Weights

### `models/nnedi3/nnedi3_weights.bin` (13.5 MB)

Neural network weights for the NNEDI3 deinterlacer. Pre-trained by tritical. These weights are loaded by the `libnnedi3.dylib` plugin at runtime for QTGMC field reconstruction.

> [!CAUTION]
> **The nnedi3 plugin does NOT use the `NNEDI3_WEIGHTS` environment variable.** It reads the weights from a hardcoded path: `/usr/local/share/nnedi3/nnedi3_weights.bin`. `setup.sh` creates a symlink there pointing to the bundle's copy. If this symlink is missing, QTGMC will fail at runtime with a file-not-found error. Fix:
> ```bash
> sudo mkdir -p /usr/local/share/nnedi3
> sudo ln -sf ~/.config/mpv/VapourSynth/models/nnedi3/nnedi3_weights.bin \
>             /usr/local/share/nnedi3/nnedi3_weights.bin
> ```
> Use `--bwdif` (Mode 5) as a symlink-free alternative, or `--hybrid --bwdif` for mixed content.

---

## Vulkan / MoltenVK Stack

The shader pass requires Vulkan. On macOS, Vulkan is translated to Metal via MoltenVK.

```
core.placebo.Shader()
    │
    ▼
libvs_placebo.dylib  →  libplacebo.360.dylib  →  libvulkan.1.4.341.dylib
                                                         │
                                                         ▼
                                                 libMoltenVK.dylib  →  Apple Metal
```

The `MoltenVK_icd.json` file in `scripts/` is a Vulkan ICD (Installable Client Driver) manifest. It tells the Vulkan loader (`libvulkan`) where to find `libMoltenVK.dylib`. `setup.sh` patches the `library_path` field in this JSON to point to the absolute install path of `lib/libMoltenVK.dylib`. The file lives in `scripts/` rather than a dedicated `vulkan/` folder because it is just a config file and the scripts directory is already included in the copy step during install.

`vstest` verifies this chain: it reads the JSON, resolves the `library_path`, and checks that the file exists.

---

## MPV Integration

The `--mpv` flag pipes the VapourSynth output live into mpv for real-time preview:

```bash
vspipe output.vpy -c y4m - | mpv - \
    --audio-file="input.mkv" \
    --sub-file="input.mkv" \
    --audio-delay="-<start_sec>" \
    --sub-delay="-<start_sec>" \
    --demuxer-max-bytes=2048M \
    --demuxer-max-back-bytes=2048M \
    --force-seekable=yes \
    --title="vsprocess: input.mkv"
```

Audio and subtitles are loaded directly from the original file, with delays adjusted to compensate for `--start` offset. The large demuxer buffer (`2048M`) allows seeking in the preview.

After closing mpv, an interactive prompt offers:
- **Enter** — exit, clean up `.vpy`
- **`e`** — proceed to encode with current settings
- **`s`** — type new vsprocess arguments and re-run the pipeline (re-executes `vsprocess` via `exec`)

---

## Bundle Management

### `collect-bundle.sh`

Creates a lightweight, self-contained distribution archive (`~/Desktop/VSBundle_ARM64.tar.gz`, ~22 MB) without bloated pre-packaged wheels or weights.

```bash
# Basic usage (defaults to ~/Desktop/VSBundle):
./collect-bundle.sh

# Custom destination and optional offline weights:
./collect-bundle.sh /path/to/staging --include-weights
```

**What it collects:**
- `lib/*.dylib` → `VSBundle/lib/` (`libMoltenVK`, `libvapoursynth`, `libvsscript`, `libvulkan`, `libzimg`)
- `plugins/*.dylib` → `VSBundle/plugins/` (all 58 C++ plugin dylibs)
- `presets/*.vpy` → `VSBundle/presets/` (reference pipelines such as `restore.vpy`)
- `bin/{vsprocess,vsdetect,vstest,vspreview}` → `VSBundle/bin/`
- `scripts/*.py` + `scripts/MoltenVK_icd.json` → `VSBundle/scripts/` (including `vsfilters.py`)
- `models/nnedi3/nnedi3_weights.bin` → `VSBundle/models/` (essential weights)
- `models/*` (optional: pass `--include-models` to package heavy ~1.4GB ONNX models)
- `README.md` → `VSBundle/README.md`
- Generates `VSBundle/setup.sh` with merged dependencies (see below)

### `setup.sh` (generated by collect-bundle.sh)

Self-contained installer generated **inside the tarball only** — it does not exist as a loose file in the live bundle directory. When extracted from `VSBundle_ARM64.tar.gz` and run on a target Mac:

1. Verifies arm64 architecture, FFmpeg, mkvmerge, and Python 3.11+
2. Copies all core libraries, plugins, binaries, presets, and helper scripts into `~/.config/mpv/VapourSynth/`
3. Patches `MoltenVK_icd.json` with the installed absolute path to `libMoltenVK.dylib`
4. Automatically downloads `nnedi3_weights.bin` from GitHub (with strict SHA-256 verification) if not already present
5. Creates the system symlink `/usr/local/share/nnedi3/nnedi3_weights.bin` (requires `sudo`)
6. Creates a clean Python virtualenv and installs all pinned packages from PyPI using its **embedded dependency manifest** (including compatibility shims for `vspreview` and `vstools`)
7. Appends environment variables (`VK_ICD_FILENAMES`, `NNEDI3_WEIGHTS`, `DYLD_LIBRARY_PATH`, `PATH`, `PYTHONPATH`) and aliases (`vspipe`, `vspreview`) to `~/.zshrc`
8. Automatically runs `vstest` self-test to verify all 20 diagnostic encode modes pass
9. Places `uninstall.sh.zip` in the bundle root (do not unzip unless you intend to run it)

### `uninstall.sh.zip`

The uninstaller is **zipped for safety** — a bare `uninstall.sh` or `vsuninstall` alias would make a destructive `rm -rf` too easy to trigger accidentally. It is not symlinked from `bin/`.

To uninstall the bundle:

```bash
cd ~/.config/mpv/VapourSynth
unzip uninstall.sh.zip
bash uninstall.sh
```

This removes the nnedi3 symlink, strips the `~/.zshrc` block, and `rm -rf`s the bundle directory.

---

## Design Decisions & Gotchas

> [!NOTE]
> This section is written specifically as a reference for AI assistants and future maintainers. Read it before modifying any pipeline logic.

### 1. Native AI Upscaling & Models via CoreML
In modern `vsprocess`, AI super-resolution and restoration networks are executed natively via `vsmlrt` using Apple's CoreML backend (`Backend.ORT_COREML()`). Models like ArtCNN and RealESRGAN are 2× super-resolution networks: specify `--model=artcnn` or `--model=realesrgan` to enable them. Output dimensions are scaled accordingly. To resize without deep-learning models, use standard bicubic/spline scaling via `--upscale-N`.

### 2. nnedi3 Weights Symlink

The `libnnedi3.dylib` plugin reads its weights from the literal path `/usr/local/share/nnedi3/nnedi3_weights.bin` — it does not respect `$NNEDI3_WEIGHTS`. This symlink must exist and point to `$BUNDLE/weights/nnedi3_weights.bin`. `vstest` reports its status. If missing, all QTGMC calls fail at frame evaluation time (not at script load time — error only appears when vspipe starts processing frames).

### 3. BestSource Cache Location

BestSource generates FFmpeg seek index files next to the source by default, cluttering the source directory. vsprocess redirects this by setting `XDG_CACHE_HOME=$HOME/.cache` and passing `cachepath=os.path.expanduser('~/.cache/bsindex')` in every BestSource call.

### 4. Combed-Frame Detection in Modes 3 and 5

**Mode 4 (Hybrid)** uses `core.std.FrameEval` with `prop_src=[prog_doubled]` to select between `deint_bob` (QTGMC or Bwdif 60p) and `prog_doubled` (progressive frames doubled via `std.Interleave`). It checks `f[0].props.get('_Combed', 0) > 0` on the current frame. An older (incorrect) implementation used 3 prop_src frames and required ≥2 votes — meaning a lone combed frame between clean frames was always voted clean.

**Mode 3 (VFR Bob)** does NOT use `FrameEval`. It uses `std.Splice` built at VPY execution time from a `get_frame()` scan that collects `_Combed` flags while `TDecimate` writes the `mkvOut` timecodes. This allows a variable output frame count: progressive frames appear once, combed frames appear as two bob fields. The `tc_file` is corrected in-place before `set_output()` so mkvmerge receives accurate per-frame timecodes.

### 5. `--denoise` Uses DFTTest

`--denoise` runs `DFTTest(sigma=16.0, tbsize=1)` — a frequency-domain Wiener filter. It is high quality but significantly slower than realtime.

### 6. Mode 3 (VFR Bob) Requires TIVTC, Not VIVTC

Only `core.tivtc` (dubhater's port) supports 2-pass VFR timecode generation via `mkvOut`. `core.vivtc` has `VFM` + `VDecimate` but cannot produce timecode files. If TIVTC is missing, vsprocess raises a `RuntimeError` with instructions.

The Mode 3 VFR Bob output is a **true variable frame-rate MKV**: film sections at 23.976fps, clean NTSC sections at 29.97fps, combed transitions at 59.94fps — no duplicate frames. The `std.Splice` clip has a different total frame count than the `TDecimate` output (N + number_of_combed_frames).

### 7. Unified Batch Execution (--batch)

All batch and queue functionality lives directly inside `vsprocess` under the `--batch` flag. The batch processor invokes `"$0" "$file" ...` recursively — where `$0` is `vsprocess` itself — preserving clean parameter forwarding without circular dependencies or external wrapper scripts.

### 8. Stdout / Stderr Redirect in VPY Files

VapourSynth's vspipe communicates over stdout using y4m format. Any `print()` call in a `.vpy` file that reaches stdout will corrupt the stream. The generated `.vpy` files immediately save stdout fd (`os.dup(1)`), redirect stdout to stderr (`os.dup2(2, 1)`), and restore it only at the very end before `set_output()`. All status `print()` calls are therefore safe.

VideoToolbox encoders don't use CRF — they use a 1–100 quality scale. vsprocess maps CRF using: `vt_quality = 85 - (CRF * 2)`, clamped to 10–100. So `--crf 12` maps to quality 61, `--crf 20` maps to 45.

### 9. SAR Reset After Shader

DVD content often has non-square SAR (e.g., `8:9` for 720×480 NTSC). The shader pass outputs square pixels (ArtCNN is pixel-exact). After the shader, vsprocess always sets `_SARNum=1, _SARDen=1` so ffmpeg/encoders don't mistakenly apply the original non-square SAR to the already-display-correct output.

### 10. Crop Is Applied Before Chroma Shift

The processing order is: deinterlace → **crop** → chroma shift → cnr → denoise → resize/shader. The chroma shift (`resize.Bicubic(src_left=-0.5)`) operates on the cropped frame, which is correct — you want to align the chroma of the active picture area, not the full field including overscan borders.

### 11. `--bwdif` Alone vs `--hybrid --bwdif`

- `--bwdif` alone → **Mode 5**: pure spatial Bwdif 60p bob on the raw interlaced stream. No VFM field-matching. Fastest deinterlace option.
- `--hybrid --bwdif` → **Mode 4**: VFM field-matches first, then uses Bwdif (instead of QTGMC) as the bob deinterlacer for combed frames. Progressive frames are doubled to 59.94fps CFR via `std.Interleave`. Same output FPS, but VFM recovers more progressive frames before the bob step — better quality, slightly slower than `--bwdif` alone.

### 12. `--nnedi3fix` and Performance

When `nnedi3fix` is used, temporal motion estimation is disabled, so the quality impact of `NNSize` and `NNeurons` is reduced — the pipeline is purely spatial. Using `--nnedi3fix` with large `--nnsize` / `--nneurons` values wastes CPU without benefit.

### 13. `--fast` in vsdetect Disables Scan

When any mode override flag is passed to vsprocess (`--ivtc`, `--progressive`, etc.), vsprocess calls `vsdetect --fast`. The fast path still runs ffprobe to get resolution, codec, FPS, field_order, SAR, and duration — but skips the idet scan entirely and returns `status=unknown`. This is an optimisation: if the user is forcing a mode, the auto-detection result is unused.

### 14. Per-Scene Filtering (`vf.rf`) vs. `core.remap.ReplaceFrames`

In Windows/AviSynth workflows, guides often reference `core.remap.ReplaceFrames(base, fix, mappings="[120 150] 800")`. That depends on `vs-remapframes`, an unmaintained Windows-only C++ plugin that is not available on macOS ARM64. In this bundle, per-scene frame replacement is handled natively via `vstools.replace_ranges`, wrapped by `vf.rf(base, fix, ranges)` / `vf.replace_frames(base, fix, ranges)` in `scripts/vsfilters.py` (and expandable via the `vsrf` snippet in VS Code). It supports both Python lists/tuples (`[(120, 150), 800]`) and legacy string ranges (`"[120 150] 800"` or `"120-150, 800"`).

---

## Troubleshooting

### `vstest` Diagnostic & Automated Test Suite

Runs a comprehensive test of all 20 environment checks and live encoding pipelines using synthetically generated test patterns:

```bash
vstest
# or directly:
~/.config/mpv/VapourSynth/bin/vstest
```

A completely passing run outputs:

```
── Environment Checks ────────────────────────────────────────────────────────
  ✓ Python virtualenv found: .../venv/bin/python3
  ✓ libvapoursynth.dylib found (Core R79, API R4.2 / R3.6)
  ✓ libvsscript.dylib found
  ✓ libMoltenVK.dylib found
  ✓ libzimg.dylib found
  ✓ ffmpeg found: /opt/homebrew/bin/ffmpeg
  ✓ ffprobe found: /opt/homebrew/bin/ffprobe
  ✓ mkvmerge found: /opt/homebrew/bin/mkvmerge
  ✓ Vulkan ICD manifest valid
  ✓ nnedi3 weights found in bundle
  ✓ nnedi3 system symlink valid: /usr/local/share/nnedi3/nnedi3_weights.bin
  ✓ Default ArtCNN shader found

── Pipeline & Mode Encode Tests ──────────────────────────────────────────────
  ✓ Mode 0 (Progressive passthrough)
  ✓ Mode 2 (Bob / QTGMC 60p)
  ✓ Mode 4 (Hybrid field-match + QTGMC)
  ✓ Mode 4 (Hybrid + BWDIF)
  ✓ Mode 2b (BWDIF spatial bob)
  ✓ Mode 1 (IVTC film recovery)
  ✓ Mode 2 (Denoise DFTTest)
  ✓ Mode 3 (2-Pass VFR Archival Bob)

═════════════════════════════════════════════════════════════════════════
  All tests passed cleanly! (Passed: 20, Warnings: 0, Failed: 0)
═════════════════════════════════════════════════════════════════════════
```

FAIL lines indicate fatal blockers. WARN lines indicate non-critical issues (e.g., Vulkan missing → add `--no-shader`; nnedi3 symlink missing → fix symlink or use Mode 5 `--bwdif`).

### Common Issues

| Symptom | Cause | Fix |
|---|---|---|
| `QTGMC` fails with file-not-found at frame eval | Missing nnedi3 symlink | `sudo mkdir -p /usr/local/share/nnedi3 && sudo ln -sf ...` or use `--bwdif` (Mode 5) for a symlink-free alternative |
| Shader pass crashes vspipe | Missing or wrong `MoltenVK_icd.json` → `library_path` | Run `vstest`; re-run `setup.sh` from the extracted bundle tarball |
| `vspipe: command not found` / dylib error | Shell environment or alias not loaded | Run `source ~/.zshrc` or invoke `$HOME/.config/mpv/VapourSynth/venv/bin/vspipe` |
| Mode 3 fails with `FATAL: missing 'tivtc' plugin` | TIVTC not in plugins/ | Verify `libtivtc.dylib` is in `plugins/`; VIVTC cannot substitute for VFR |
| Output video has wrong aspect ratio | Old SAR from source overriding display-correct output | Already fixed by SAR reset in VPY — if still wrong, check muxer |
| Shader runs but output looks identical or blurry | `UPSCALE=1` — shader auto-suppressed | Use `--upscale-2` to activate shader |
| Huge `.bsindex` files in source directory | Old BestSource without cachepath redirect | Ensure `XDG_CACHE_HOME` and `cachepath=~/.cache/bsindex` are set |

---

## Credits

- **VapourSynth Engine** — Fredrik Mellbin
- **BestSource** — Fredrik Mellbin
- **MVTools** — Fizick, Manao, VapourSynth community
- **NNEDI3** — tritical / dubhater
- **EEDI2 / EEDI3m** — tritical / HomeOfVapourSynth
- **TIVTC / VIVTC** — dubhater
- **Cnr2** — dubhater
- **Bwdif** — VapourSynth community
- **AWarpSharp2** — VapourSynth community
- **DFTTest / FFT3DFilter** — VapourSynth community
- **HQDn3D** — VapourSynth community
- **vs-placebo** — Niklas Haas (libplacebo project)
- **MoltenVK** — The Brenwill Workshop / Khronos Group
- **ArtCNN Shaders** — ArtCNN Project Authors
- **havsfunc / mvsfunc** — Holy Grail of Video Encoding community
- **JET (Jaded-Encoding-Thaumaturgy)** — vstools, vsrgtools, vsexprtools, vsmasktools, vsdenoise, vsdeband, vsaa, vsdeinterlace, vsanalog packages
- **zimg** — Sekrit-twc