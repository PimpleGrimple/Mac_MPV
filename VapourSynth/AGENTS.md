# VapourSynth Setup — AI Assistant & Maintainer Manual (`AGENTS.md`)

This document is the authoritative technical specification for `~/.config/mpv/VapourSynth/`. Read it **before** editing any script, preset, symlink, `setup.sh`, or `.gitignore` rule. Human-facing documentation lives in [`README.md`](README.md).

---

## 1. Architecture Overview

The restoration pipeline has three phases: **detection → VPY generation → encode**.

```text
Input file
  │
  ▼
bin/vsdetect (ffprobe + ffmpeg idet)
  │  WIDTH|HEIGHT|CODEC|FPS_R|FPS_FLOAT|FO|SAR|DURATION|
  │  STATUS|DETECTED_FO|I_RATIO|P_RATIO|REP_RATIO
  ▼
bin/vsprocess (bash) → bin/gen-vpy.py (writes self-contained .vpy)
  │  imports scripts/vsload.py -> vsload.load(core)
  │  loads presets/{deinterlace,chroma,denoise,deband,upscale}.vpy
  ▼
vspipe -c y4m - ───────────────────────────────────────► ffmpeg (MKV encode)
                                                             │
                                                   [Mode 3 VFR only]
                                                             ▼
                                                   mkvmerge (embed corrected VFR timecodes)
```

### Mode 3 (Archival VFR Bob) — Two-Pass Internals
- **Pass 1:** Minimal `.vpy` runs `tivtc.TFM` + `tivtc.TDecimate(mode=4, hybrid=2, vfrDec=1)` to write `_matches.txt` and `_metrics.txt`. (`vivtc` cannot generate VFR timecodes; `libtivtc.dylib` is mandatory.)
- **Pass 2:** Reads those files back with `TFM(input=...)` + `TDecimate(mode=5, mkvOut=tc_file)`, evaluates `_Combed` flags while `tc_file` is written, splits durations in half for combed frames, bobs with `QTGMC(FPSDivisor=1)`, splices progressive + bobbed frames, then muxes corrected timecodes with `mkvmerge`.

---

## 2. Reversed Symlink Layout & Binary Patches (CRITICAL)

Real binaries for VapourSynth core and pip wheel plugins live **outside `venv/`** so they are tracked in git and survive `venv` rebuilds. **Do not flip them back inside `venv/`.**

### Real files kept outside `venv/`
- `lib/libvapoursynth.4.dylib` (Core R79, API R4.2) — **do NOT recreate unversioned `lib/libvapoursynth.dylib`** (explicitly removed per user preference).
- `lib/libvapoursynthfilters.dylib` — must sit physically beside `libvapoursynth.4.dylib` so `dlopen` resolves it.
- `lib/libvsscript.dylib`
- `lib/pip/` — sidecar dependencies copied from the pip wheels so relinked plugins stay self-contained:
  - `libz.1.3.2.dylib`, `libboost_charconv.dylib` (used by `akarin`)
  - `libfftw3f.3.dylib` (used by `mvutensils`; placed in `lib/pip/` to avoid colliding with `lib/libfftw3f.3.dylib`)
- `plugins/pip/` — real directory containing `akarin/`, `mvutensils/`, `vsanalog/`, `vszip/`, `zsmooth/`, `edgemasks.dylib`, `znedi3.dylib`, and `nnedi3_weights.bin -> ../../models/nnedi3/nnedi3_weights.bin`.

### Patched `@loader_path` entries inside `plugins/pip/`
- `plugins/pip/akarin/libakarin.dylib` was patched via `install_name_tool` + `codesign --force --sign -`:
  - `@loader_path/../../../vapoursynth_akarin.dylibs/libz.1.3.2.dylib` → `@loader_path/../../../lib/pip/libz.1.3.2.dylib`
  - `@loader_path/../../../vapoursynth_akarin.dylibs/libboost_charconv.dylib` → `@loader_path/../../../lib/pip/libboost_charconv.dylib`
- `plugins/pip/mvutensils/mvutensils.dylib` was patched via `install_name_tool` + `codesign --force --sign -`:
  - `@loader_path/../../../vapoursynth_mvutensils.dylibs/libfftw3f.3.dylib` → `@loader_path/../../../lib/pip/libfftw3f.3.dylib`
- Any replacement of those two `.dylib`s requires re-applying the `install_name_tool` + ad-hoc `codesign` step for `arm64`.

### Symlinks inside `venv/lib/python3.*/site-packages/vapoursynth/`
- `libvapoursynth.4.dylib -> ../../../../../lib/libvapoursynth.4.dylib`
- `libvapoursynthfilters.dylib -> ../../../../../lib/libvapoursynthfilters.dylib`
- `libvsscript.dylib -> ../../../../../lib/libvsscript.dylib`
- `plugins -> ../../../../../plugins/pip`

### Intentional absence of `lib/plugins`
- **Do NOT recreate `lib/plugins -> ../plugins/pip`.** VapourSynth resolves its built-in autoload dir relative to the real path of `libvapoursynth.4.dylib`. The user explicitly removed `lib/plugins` because `vsload.load(core)` loads everything (including `plugins/pip/` via the `venv/.../plugins` symlink).
- `bin/vstest` intentionally logs `INFO` (not `FAIL`) when built-in autoload is skipped without `lib/plugins`.

---

## 3. `scripts/vsload.py` Contract

1. **Always call `vsload.load(core)` with the script's own `vs.core`.** mpv recreates `vs.core` multiple times per playback session (probe + real playback). Module-level `LoadPlugin` calls become cached no-ops on subsequent imports, leaving new cores empty.
2. **Never pass `_DEPS` entries to `core.std.LoadPlugin`:**
   - `libplacebo.360.dylib`
   - `libvs_placebo.dylib`
   - `libshaderc_shared.1.dylib`
   - `libvulkan.1.4.341.dylib`
   - `liblcms2.2.dylib`
   - `libdovi.3.3.2.dylib`
   - `libvmaf.3.dylib`
   - Loading them causes plugin registry corruption (`core.misc` disappears) or fatal double-`VkInstance` segfaults when mpv runs `gpu-api=vulkan`.
3. **Double-load guard (`_FILE_IDS`):** Calling `LoadPlugin` twice on the same core leaves dangling pointers and causes `core.ort` segfaults. `_FILE_IDS` caches registered plugin identifiers per filename and skips already-registered dylibs on the same core.
4. **Recursive glob for `plugins/pip/`:** `venv/lib/python*/site-packages/vapoursynth/plugins/**/*.dylib` follows the `plugins -> ../../../../../plugins/pip` symlink and returns all 7 backed-up wheel plugins.
5. **Preset loader:** `vsload.preset(name)` imports `VapourSynth/presets/<name>.vpy` into `sys.modules` as `vspreset_<name>`.

---

## 4. Vulkan / MoltenVK Stack

```text
core.placebo.Shader() / hdr_analyse.py
  → libvs_placebo.dylib → libplacebo.360.dylib → libvulkan.1.4.341.dylib → libMoltenVK.dylib → Apple Metal
```

- `scripts/MoltenVK_icd.json` must use the portable relative path: `"library_path": "../lib/libMoltenVK.dylib"`.
- `plugins/libvulkan.1.4.341.dylib` is a gitignored symlink to `../lib/libvulkan.dylib` recreated by `setup.sh`.
- `vstest` no longer checks for any GLSL shader (`DEFAULT_SHADER` / `ArtCNN_C4F32.glsl` was intentionally removed — do not re-add GLSL dependencies to `VapourSynth/`).

---

## 5. Binary, Model & API Gotchas

| Component | Exact Behavior / Constraint |
| :--- | :--- |
| **SVPFlow (`core.svp1.Super`)** | **8-bit only.** Raises `SVSuper: Clip must be YUV420P8 or YUV444P8` on 10/16-bit input. `presets/interp.vpy` defaults to `method='mvtools'` (`core.mv.FlowFPS`, verified on `YUV420P8`, `YUV420P10`, `YUV420P16`). `method='svp'` auto-routes `bits_per_sample > 8` to `mvtools`; use `method='svp_8bit'` to force 8-bit SVPFlow. |
| **Color Matrix (`_detect_matrix`)** | Implemented in both `presets/interp.vpy` and `presets/upscale.vpy`. Reads `_Matrix` from frame 0 (`1→709`, `5→470bg`, `6→170m`, `9→2020ncl`), falling back to `'170m'` (SD `height <= 576`) or `'709'` (HD/UHD). **Never re-hardcode `matrix_in_s='709'` / `matrix_s='709'`.** |
| **FP16 ONNX Models (`SPAN/`, `RealESRGANv2/2x_AnimeJaNai_SD_V1beta34*`, `temporalfix/`)** | Require **`vs.RGBH`** input and `core.ort.Model([clip], network_path=..., provider='COREML', fp16=True)`. Passing `vs.RGBS` raises `operator(): the onnx requires input to be of type fp16`. |
| **`anitoon/2x_AniToon_RPLKSRL_280K.onnx`** | Overflows in FP16 (requires BF16/TF32). Intentionally omitted from `presets/upscale.vpy` (`anitoon_model` maps only `'s'` and `'m'`). |
| **`CoreMLExecutionProvider` teardown** | Creating multiple `core.ort.Model` CoreML sessions in one Python process (or exiting after certain CoreML sessions) can segfault (`exit 139`) *after* frames render cleanly. Test each ONNX model in its own subprocess. |
| **`nnedi3` weights path** | `libnnedi3.dylib` ignores `NNEDI3_WEIGHTS` and reads `/usr/local/share/nnedi3/nnedi3_weights.bin`. `setup.sh` creates this symlink via `sudo` when possible. |
| **`vs_temporalfix==2.4.2`** | **Must** be installed with `--no-deps` in `setup.sh`. Its dependencies pull a newer VapourSynth + `edgemasks 5.0` (API R4.3), breaking VapourSynth 79 (API R4.2). |
| **`oidn/`** | Expects mod16 `RGBS` input. Extracted in `models/oidn/`; not yet wired into `presets/denoise.vpy`. |
| **`rife_v4.26`** | Stricter mod64 input alignment than `v4.25`. Default in `interp.vpy` is `rife_model='v4_25'`. All 5 enums (`v4_25`, `v4_25_lite`, `v4_25_heavy`, `v4_26`, `v4_26_heavy`) exist in `scripts/vsmlrt.py`. |
| **`vspreview` + `vstools >= 3.4.5`** | `setup.sh` appends `vs_object = VSObject` to `venv/lib/.../vstools/__init__.py`. |
| **BestSource index cache** | `gen-vpy.py` passes `cachepath=os.path.expanduser('~/.cache/bsindex')` so large `.bsindex` files never pollute media folders. |
| **Dynamic `core.max_cache_size`** | `gen-vpy.py` auto-sizes from physical RAM (`5632 MB` for ≤8 GB, `11264 MB` for ≤16 GB, else `(GB - 4) * 1024`, floor `4096 MB`). |

---

## 6. `setup.sh`, Git Tracking & Repo Rules

### `.gitignore` scope
- **Inside `VapourSynth/` (ignored):** `models/`, `venv/`.
- **Inside `VapourSynth/` (tracked):** `bin/`, `lib/` (incl. `lib/pip/`), `plugins/` (incl. `plugins/pip/`, `plugins/models -> ../models`, and `plugins/libvulkan.1.4.341.dylib -> ../lib/libvulkan.dylib`), `presets/`, `scripts/`, `setup.sh`, `uninstall.sh.zip`, `README.md`, `AGENTS.md`.
- **Inside `../archive/` (tracked):** **Only** `archive/build-mpv-custom.sh` and `archive/patches/`. Everything else (including `archive/vapoursynth/collect-bundle*.sh`) is ignored via `archive/*`.

### `setup.sh` caveat
`setup.sh` currently still lists the 7 wheel plugin packages (`vapoursynth-akarin`, `vapoursynth-vszip`, `vapoursynth-znedi3`, `vapoursynth-edgemasks`, `vapoursynth-mvutensils`, `vapoursynth-zsmooth`, `vsanalog`) in `TMP_DEPS` and installs them from PyPI before replacing `venv/.../plugins` with the symlink to the backed-up `plugins/pip/`. If a wheel is ever yanked from PyPI, remove those 7 entries from `TMP_DEPS` so offline fallback uses `plugins/pip/` directly.

### Hygiene
- Keep example paths generic (e.g., `~/path/to/input.mkv` in `presets/restore.vpy`). Never commit hardcoded `/Users/<user>/...` paths.
- Recreate `plugins/models` as relative `../models` if missing.
- Never commit changes unless the user explicitly asks.

---

## 7. Verification Checklist After Any Edit

```bash
# 1. Shell syntax checks
bash -n ~/.config/mpv/VapourSynth/setup.sh
bash -n ~/.config/mpv/VapourSynth/bin/vstest

# 2. Verify vsload + all pip namespaces + ORT
~/.config/mpv/VapourSynth/venv/bin/python3 -c '
import os, sys; sys.path.insert(0, os.path.expanduser("~/.config/mpv/VapourSynth/scripts"))
import vapoursynth as vs, vsload
core = vs.core; n = vsload.load(core)
assert all(hasattr(core, ns) for ns in ["akarin", "vszip", "znedi3", "zsmooth", "edgemasks", "mvu", "analog"])
core.ort.Version(); print(f"OK: {n} plugins")
'

# 3. Full diagnostic suite (when changing lib/, plugins/, bin/, or presets/)
~/.config/mpv/VapourSynth/bin/vstest
```
