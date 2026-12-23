# `auto_brightness` + CABC for macOS mpv

Automatic macOS display brightness management and **Content-Adaptive Backlight Control (CABC)** for `mpv` (`vo=gpu-next`), built for Apple Liquid Retina / XDR panels using private `DisplayServices.framework` APIs, a Lua runtime actuator/synchronizer, a `libplacebo` `OUTPUT` gain shader, and a resumable multi-backend Python HDR luminance analyzer.

---

## Table of Contents

1. [Architecture Overview](#1-architecture-overview)
2. [File Inventory](#2-file-inventory)
3. [How `main.lua` Works (Baseline Brightness & Owner Orchestration)](#3-how-mainlua-works-baseline-brightness--owner-orchestration)
4. [How `cabc.lua` Works (Curve Conditioning & 60 Hz Synchronizer)](#4-how-cabclua-works-curve-conditioning--60-hz-synchronizer)
5. [How `cabc_gain.hook` Works (Shader Stage & Math)](#5-how-cabc_gainhook-works-shader-stage--math)
6. [How `hdr_analyse.py` Works (Offline / Detached Background Scanner)](#6-how-hdr_analysepy-works-offline--detached-background-scanner)
7. [Cache & IPC Files](#7-cache--ipc-files)
8. [Configuration Reference (`auto_brightness.conf` & `cabc.conf`)](#8-configuration-reference-auto_brightnessconf--cabcconf)
9. [Keybindings, Script Messages & HUD](#9-keybindings-script-messages--hud)
10. [Known Limitations, Open Investigations & TODOs](#10-known-limitations-open-investigations--todos)

---

## 1. Architecture Overview

On macOS displays with hardware backlight control via `DisplayServices`, showing dark HDR scenes at full 500-nit backlight wastes power and elevates black levels/blooming. CABC lowers the panel backlight during dark scenes to `target_nits` (`10..500` nits) and simultaneously boosts the video pixel values by the exact reciprocal optical gain:

$$\text{gain}(t) = \frac{\text{peak}}{\text{target\_nits}(t)}, \qquad \text{emitted\_light} = \underbrace{\frac{\text{target\_nits}(t)}{\text{peak}}}_{\text{DisplayServices linear}} \times \underbrace{\text{gain}(t)}_{\text{cabc\_gain.hook}} \times \text{pixel} = \text{pixel}$$

```
  Video file (MKV/MP4)
         │
         ▼
  ┌─────────────────────┐   --detach (on Alt+x / Alt+X / auto)   ┌───────────────────────────────┐
  │     main.lua        ├───────────────────────────────────────▶│       hdr_analyse.py          │
  │  • DisplayServices  │                                        │  1. dovi_tool (RPU L1)        │
  │  • Desktop save/    │   writes <md5>.progress.json (2s)      │  2. hdr10plus_tool (MaxScl)   │
  │    restore          │◀─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─┤  3. ffmpeg max(RGB) slices    │
  │  • SDR / inv_tm /   │                                        └──────────────┬────────────────┘
  │    HDR state        │   writes <md5>.curve.json                             │
  └─────────┬───────────┘                                                       ▼
            │ ctx                                                ~/.config/mpv/cache/scripts/hdr_analysis/
            ▼
  ┌─────────────────────┐   60 Hz timer:
  │     cabc.lua        │   1. DisplayServicesSetLinearBrightness(rt_linear_current)
  │  • Curve builder    │   2. change-list glsl-shader-opts add cabc_gain=<gain>
  │  • 60 Hz smoother   │─────────────────────────┐
  │  • ASS HUD & scan   │                         ▼
  │    progress poller  │              ┌─────────────────────┐
  └─────────────────────┘              │   cabc_gain.hook    │
                                       │  //!HOOK OUTPUT     │
                                       │  pow(2.2) * gain    │
                                       └─────────────────────┘
```

### Why `main.lua` + `cabc.lua` are split
`mpv` loads `main.lua` as the single script entry point. `main.lua` owns the macOS `DisplayServices` FFI handle, desktop brightness capture/restoration, window-focus gating, `target-peak` locking, and static SDR / inverse-tone-mapping / static-HDR brightness levels. It constructs a `ctx` table and loads `cabc.lua` as an optional HDR owner (`ctx.hdr_owner`). When CABC has an active curve for an HDR video, `main.lua` yields HDR brightness control to `cabc.lua`; otherwise, `main.lua` falls back to its static `hdr_brightness` level.

---

## 2. File Inventory

| File | Location | Role |
| :--- | :--- | :--- |
| [`main.lua`](main.lua) | `scripts/auto_brightness/main.lua` | Entry point, `DisplayServices` FFI, desktop brightness save/restore, SDR/inv_tm/HDR baseline controller, `target-peak` sync, keybindings, `ctx` wiring. |
| [`cabc.lua`](cabc.lua) | `scripts/auto_brightness/cabc.lua` | Curve loader & 6-stage conditioner, 60 Hz runtime actuator/shader synchronizer, `cabc_gain.hook` lifecycle manager, diagnostic HUD & scan progress poller. |
| [`cabc_gain.hook`](cabc_gain.hook) | `scripts/auto_brightness/cabc_gain.hook` | `libplacebo` `//!HOOK OUTPUT` shader multiplying linearized pixel values by `cabc_gain`. |
| [`hdr_analyse.py`](hdr_analyse.py) | `scripts/auto_brightness/hdr_analyse.py` | Standalone Python 3 + `dovi_tool` / `hdr10plus_tool` / `ffmpeg` HDR per-frame `max(RGB)` & `avg(RGB)` scanner with crash-safe supervisor and resumable slices. |
| [`cabc.conf`](../../script-opts/cabc.conf) | `script-opts/cabc.conf` | User overrides read by `mp.options.read_options(options, "cabc", ...)`. |

---

## 3. How `main.lua` Works (Baseline Brightness & Owner Orchestration)

### 3.1 `DisplayServices.framework` FFI
`main.lua` loads `/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices` via LuaJIT `ffi.load` and resolves four functions:
- `DisplayServicesGetBrightness(display, float*)` / `DisplayServicesSetBrightness(display, float)` — the perceptual macOS slider register (`0.0..1.0`).
- `DisplayServicesGetLinearBrightness(display, float*)` / `DisplayServicesSetLinearBrightness(display, float)` — the linear backlight register (`0.0005..1.0`, clamped in `set_linear_brightness`).

It also declares `realpath`, `CC_MD5` (from `libSystem`, used by `cabc.lua` for cache keys matching Python's `hashlib.md5`), and `nanosleep` (for blocking shutdown fades).

Both `set_linear_brightness` and `set_slider_brightness` deduplicate writes using a `0.002` deadband against `last_applied_linear` / `last_applied_slider` unless `force == true`.

### 3.2 Static Level Parsing (`apply_static_levels`)
At startup (and when relevant `auto_brightness` options change), `sdr_brightness`, `inv_tm_brightness`, and `hdr_brightness` are parsed by `parse_level()`:
- `"<num>nits"` (or `"<num>n..."`) → converted to `nits / display_peak_nits`.
- `"<num>/16"` → if `DisplayServices` slider + linear APIs are available, temporarily sets the slider to `step / 16`, reads back the true linear register, and restores the original slider brightness; falls back to `(step / 16)^2.2` if unavailable.

Resulting linear fractions are stored in `options.sdr_linear`, `options.inv_tm_linear`, and `options.hdr_linear` (clamped to `[0.0005, 1.0]`).

### 3.3 HDR Detection (`is_hdr_video`)
Returns `true` if **any** of these hold:
1. `video-params/sig-peak > 101.0`
2. `video-params/gamma` is `"pq"` or `"hlg"`
3. `video-params/colormatrix == "dolbyvision"`
4. `video-out-params/scene-max-r > 0`
5. The lowercase file `path` matches `"dovi"`, `"dolbyvision"`, `"dolby.vision"`, or `"[.%-_]dv[.%-_]"` (fallback before `video-params` settles on some Profile 5 files).

### 3.4 Window Activity & `target-peak` Sync
- `refresh_window_active()` sets `window_active = false` if `vo-configured` is `false`, `idle-active` is `true`, or (`only_when_focused ~= false` and `focused` is `false`).
- `sync_target_peak()` saves the previous `target-peak` on HDR videos and sets `target-peak` to `display_peak_nits` (`500.0`). `restore_target_peak()` restores it on `idle-active`, `file-loaded`, and `shutdown`, but only if `target-peak` still matches the value `main.lua` forced (`±0.01`).

### 3.5 Brightness Controller State Machine (`create_brightness_controller`)
Tracks four states (`bl_state`): `nil` (desktop), `"sdr"`, `"inv_tm"`, `"hdr"`:
1. **Desktop capture**: Attempts up to 3 times (`BL_CAPTURE_MAX_ATTEMPTS = 3`) to save both `bl_desktop` (slider, only if `<= 0.999` so an uninitialized `1.0` doesn't overwrite a dimmed desktop) and `bl_desktop_lin` (linear).
2. **Active playback**:
   - HDR + `cabc.is_enabled() and cabc.is_active()` → `apply_hdr_target(true)`: cancels any baseline fade, invalidates write caches, and calls `cabc.reapply_current()`.
   - HDR without active CABC → writes `options.hdr_linear`.
   - `inverse-tone-mapping == true` → writes `bl_current_invtm`.
   - Otherwise (if `jump_to_sdr_on_start == true`) → writes `bl_current_sdr`.
3. **Leaving / unfocusing / idle / shutdown**:
   - If leaving active HDR CABC, calls `cabc.suspend()` (which resets `cabc_gain` to `1.0` and removes the HUD).
   - Restores `bl_desktop_lin` (when coming from linear HDR) or `bl_desktop` (slider), optionally using a 12-step async timer fade (`fade`) or an 8-step `nanosleep` blocking fade (`shutdown_fade`).
   - If `remember_sdr_adjustments == true`, records the user's current SDR linear brightness before leaving `"sdr"`.

### 3.6 Lifecycle Event Order (`file-loaded`)
On `file-loaded`:
1. `refresh_window_active()`, `restore_target_peak()`, `sync_target_peak()`.
2. `cabc.on_file_loaded()` runs **first** so that if a cached curve exists, CABC engages immediately (which calls `ctx.on_owner_active_changed()` → `brightness.reset_state()`).
3. Only if `not hdr_owner_enabled()` does `brightness.on_file_loaded()` run, avoiding a 1-frame flash to static `hdr_linear` (`1.0`).

---

## 4. How `cabc.lua` Works (Curve Conditioning & 60 Hz Synchronizer)

### 4.1 Curve Loading & Cache Validation (`try_load_curve`)
1. Resolves `path` via `ffi.C.realpath` (matching Python's `Path(path).resolve()`) and computes lowercase hex `CC_MD5`.
2. Reads `<CACHE_DIR>/<md5>.curve.json` and parses JSON via `mp.utils.parse_json`.
3. Verifies `data.src_size == file_info.size`; if mismatched, deletes the stale `.curve.json` and returns `false`.
4. Verifies `series[1]` has `t`, `p`, `a` keys; otherwise deletes the malformed file.
5. Calls `engage_curve_mode(raw, curve_path, is_hot_swap)`.

If no curve is cached and no export is in flight, `try_engage()` checks `<md5>.progress.json`: if an external/detached scan is currently running (`state` not `"done"`/`"failed"` and `os.time() - st.time <= 900`), it automatically calls `start_scan_poll(path, md5, true)` to reattach the scan progress bar. Otherwise, if `auto_export_hdr_curve == true` (default `false`) on initial load, it triggers `trigger_metadata_export(true)`.

### 4.2 Six-Stage Curve Conditioning (`build_curve_from_raw_series`)
Whenever a curve loads or any curve-shaping option changes (`schedule_curve_recompute` debounced at `120 ms`), `cabc.lua` transforms the raw `{t, p, a, cut}` series into `{t, nits, cut}`:

1. **Step 1 — Windowed Percentile Despike (`windowed_percentile`)**:
   Suppresses isolated 1–2 frame specular spikes over `hdr_despike_window` (`0.15s`) at `hdr_peak_percentile` (`99.995`).
   - When `pct >= 99.9`, uses an $O(N)$ monotonic deque sliding maximum (zero per-frame table allocations or sorts).
   - When `pct < 99.9`, uses a head-indexed sliding window with a single reused scratch array.
2. **Step 2 — Cut Detection (`is_cut`)**:
   Marks frame `i` as a cut if `series[i].cut == true` **or** `is_confirmed_jump()` detects a jump $\ge$ `scene_threshold_high` (`12.0 dB` $\approx 4\times$ nits ratio, using $20\log_{10}(v / v_{\text{prev}})$) sustained for `cut_confirm_samples` (`2` frames), rate-limited by `cut_min_interval` (`0.3s`).
3. **Step 3 — Peak / Average Blend (`eff`)**:
   - If `preserve_highlights == true`: `eff[i] = pct_vals[i]` (100% peak).
   - If `preserve_highlights == false`: `eff[i] = (1 - avg_weight) * pct_vals[i] + avg_weight * series[i].a`.
4. **Step 4 — Comfort Envelope (`comfort`)**:
   Clamps targets to `[max(0.1, min_panel), display_peak_nits]`:
   - `is_cut[i] == true` → snaps immediately to `target`.
   - `target > cur` → exponential rise with time constant `backlight_rise_tau` (`0.15s` default; `0.08s` in `cabc.conf`).
   - `target <= cur` → smooth log-linear decay at `backlight_decay` dB/s (`10.0` dB/s default; `5.0` dB/s in `cabc.conf`) via $10^{-(\text{decay} \cdot \Delta t)/20}$.
5. **Step 5 — Cut-Bounded Predictive Lookahead (`ahead`)**:
   Scans ahead up to `t + backlight_lead_time` (`0.15s`) taking `max(comfort[k])` so intra-scene brightening starts early enough to avoid clipping, **stopping immediately at `k > i and is_cut[k]`** so upcoming scene cuts never pull brightness forward before the cut frame.
6. **Step 6 — Hardware Smoothing (`hw_cmd`)**:
   Shapes physical rise with `hw_tau = 0.06s` and fall with `backlight_decay` dB/s, passing `is_cut[i]` straight through without smearing.

### 4.3 Curve Sampling (`sample_curve`)
Binary-searches `curve` for `t`:
- If `p2.cut == true` (or `p2.t - p1.t <= 0.0001`), returns `p1.nits` without interpolating across the cut boundary (preventing 1-frame pre-cut ramp bleed).
- Otherwise linearly interpolates between `p1` and `p2`.

### 4.4 60 Hz Runtime Actuator & Shader Synchronizer (`frame_timer` → `step_runtime_smoothing`)
`engage_curve_mode` attaches `cabc_gain.hook` (and watches `glsl-shaders` so if another profile/script clears shaders, `cabc_gain.hook` is re-appended automatically) and starts a `1/60s` periodic timer:
1. Calls `update_cabc_curve_playback(t)` with `mp.get_property_number("time-pos", nil)`:
   - Checks `is_hdr_cached()` (`HDR_CACHE_TTL = 0.008s`); if HDR disappears for `> 2.0s` (`HDR_GATE_GIVEUP_S`), disengages CABC and resets brightness.
   - Computes `rt_linear_target` (`target_nits / peak` if `gain_enabled`, else `static_hdr_linear()`) and `rt_gain_target`.
2. Calls `step_runtime_smoothing()`:
   - Computes clamped `dt` (`1/60` fallback if `<= 0` or `> 0.25`).
   - **Backlight smoothing**: `rt_linear_current = smooth_step(rt_linear_current, rt_linear_target, dt)`.
     `smooth_step` uses `runtime_smooth_tau` (`0.06s` default, `0.05s` in `cabc.conf`), scaled by `runtime_cut_tau_scale` (`0.4`) whenever `|target - cur| / max(|target|, 0.001) > 0.30`.
     Writes to `DisplayServicesSetLinearBrightness(rt_linear_current, true)` whenever `|rt_linear_current - last_linear_target| > backlight_write_threshold / peak`.
   - **Shader gain synchronization**:
     - If `|shader_delay| < 1e-4`: `gain_lin_current = rt_linear_current` (exact 1:1 frame lock so `backlight × gain == peak`).
     - If `shader_delay ~= 0`: samples `sample_curve(t - shader_delay)` and applies the identical `smooth_step` filter.
     - Computes `desired = clamp(1 / gain_lin_current, 1.0, peak / min_nits)`, optionally damped by `sync_shader_ramp` (ms).
     - Pushes at 60 Hz whenever `|gain - last_gain| > 0.0005 * max(gain, 1.0)` using `change-list glsl-shader-opts add cabc_gain=%.4f` (preserving other shaders' options).
   - Calls `update_osd(rt_linear_current * peak, gain)` (throttled to `osd_update_interval = 0.067s`).

---

## 5. How `cabc_gain.hook` Works (Shader Stage & Math)

```glsl
//!PARAM cabc_gain
//!DESC CABC optical gain.
//!TYPE float
//!MINIMUM 1.0
//!MAXIMUM 5000.0
1.0

//!HOOK OUTPUT
//!BIND HOOKED
//!WHEN cabc_gain 1.001 >
//!DESC CABC Backlight Gain Compensation

vec4 hook()
{
    vec4 c = HOOKED_tex(HOOKED_pos);
    vec3 linear = pow(max(c.rgb, 0.0), vec3(2.2));
    linear = clamp(linear * cabc_gain, 0.0, 1.0);
    c.rgb = pow(linear, vec3(1.0 / 2.2));
    return c;
}
```

- **Hook stage (`//!HOOK OUTPUT`)**: Runs **after** `libplacebo` scaling, color conversion, and tone-mapping (`tone-mapping=spline`), right before dithering/swapchain output.
  - Why not `//!HOOK MAIN`? `MAIN` is still in the source's non-linear transfer function (PQ/HLG/gamma), not linear light.
  - Why not `//!HOOK LINEAR`? `LINEAR` is before tone-mapping; multiplying by `cabc_gain` there would cause `spline` to compress the boosted brightness back down.
- **Zero-cost bypass (`//!WHEN cabc_gain 1.001 >`)**: When CABC gain is disabled or near `1.0x`, `libplacebo` skips the pass entirely.
- **Uniform updates**: `//!PARAM cabc_gain` updates as a GPU uniform in `vo=gpu-next` via `glsl-shader-opts`.

---

## 6. How `hdr_analyse.py` Works (Offline / Detached Background Scanner)

`hdr_analyse.py` probes the file with `ffprobe` and tries three backends in priority order (unless overridden with `--method`):

### 6.1 Backends
1. **Dolby Vision (`dovi_tool`)**:
   Runs `dovi_tool extract-rpu` followed by `dovi_tool export -l level1=... -d scenes=... -f json`. Converts 12-bit RPU `max_pq` / `avg_pq` (`0..4095`) via ST.2084 EOTF (`pq_to_nits`) and records native RPU scene cuts. Typically finishes in ~3s with no video decode.
2. **HDR10+ (`hdr10plus_tool`, HEVC only)**:
   Runs a fast 50-frame probe first (`-l 50`) so plain HDR10 fails fast; if present, runs full `hdr10plus_tool extract` and reads `LuminanceParameters.MaxScl` (peak) and `AverageRGB` (avg) plus `SceneFrameIndex == 0` cuts.
3. **FFmpeg `max(RGB)` Resumable Pipeline (`ffmpeg`)**:
   Used for plain HDR10, HLG, AV1, or forced `--method ffmpeg` (`Alt+X`).
   - **Decoder selection**: Uses `-hwaccel videotoolbox` except for `HWDEC_BLACKLIST = {"av1"}`, which forces `-hwaccel none -c:v libdav1d -export_side_data film_grain`.
   - **Filter graph (`MAXRGB_GRAPH`)**:
     1. Downscales to at most `ANALYSIS_WIDTH = 1920` px wide (`scale='min(iw,1920)':-1:flags=neighbor`) — 640px missed ~20% of small highlights by >10%; 1920px preserves small specular peaks without upscaling 720p/1080p sources.
     2. Forces `setparams=colorspace=bt2020nc` and converts to `gbrp10le`, extracts `r/g/b`, blends `r`+`g`+`b` with `lighten` to compute per-pixel $\max(R,G,B)$.
     3. Converts to `yuv420p10le` and runs `signalstats,metadata=print` to log `YMAX` and `YAVG` per frame in limited-range 10-bit (`64..940`), which are then mapped through `pq_to_nits` or `hlg_to_nits` (for `arib-std-b67`).
   - **Scene-cut derivation (`_derive_scene_cuts`)**: Marks `cut = True` when `|Δa| / max(prev_a, 2.0) > 0.20` or `|Δp| / max(prev_p, 2.0) > 0.50`, separated by at least `0.4s` (disabled with `--no-scdet`).
   - **Resumable slices**: Splits duration into `SEGMENT_SEC = 300s` slices (`HDR_SEGMENT_SEC` env override) with `0.5s` overlap (`SEGMENT_OVERLAP`), deduplicated using `max(0.002, 0.4 / fps)`. Hardware-decoded codecs run `1` worker; software-decoded codecs run `WORKERS = 2` parallel `ffmpeg` processes at `nice 10` (`NICE_LEVEL = 10`) with up to `3` retries per slice.

### 6.2 Detached Supervisor & Crash Recovery
When launched by `cabc.lua` with `--detach`:
1. `launch_detached` spawns a new session (`start_new_session=True`), logs to `<md5>.log`, and returns immediately.
2. `supervise` acquires `<md5>.lock`, starts a 2s heartbeat thread (`_Progress`) computing live completion %, speed (`x realtime`), and ETA from completed `seg_NNNN.txt` files plus the tail `pts_time` of active `seg_*.tmp` files, and writes `<md5>.progress.json` atomically.
3. If the worker crashes or exits with `EXIT_RESUME (75)`, `supervise` restarts it (up to `MAX_RESTARTS = 10`, or 3 stalled restarts with no new segments) while preserving all completed segments.
4. On completion, writes `<md5>.curve.json` atomically, deletes `.partial/` and `.lock`, marks `.progress.json` `"done"`, and sends a macOS notification (`osascript`, `--notify`). Closing `mpv` mid-scan does **not** interrupt the background supervisor.

### 6.3 CLI Flags (`hdr_analyse.py`)
```text
hdr_analyse.py <video> [--force] [--fresh] [--no-scdet] [--workers N] [--method auto|dovi|hdr10plus|ffmpeg] [--detach]
```
- `--force`: Re-analyze even if `<md5>.curve.json` exists (reuses `.partial/` slices if present).
- `--fresh`: Discard saved `.partial/` progress and start from zero.
- `--no-scdet`: Skip `_derive_scene_cuts` on FFmpeg scans.
- `--workers` / `--chunks`: Number of parallel FFmpeg workers for software-decoded codecs.
- `--method`: Force `dovi`, `hdr10plus`, or `ffmpeg`.
- `--detach`: Daemonize into own session and exit immediately.

---

## 7. Cache & IPC Files

All generated artifacts live in `~/.config/mpv/cache/scripts/hdr_analysis/`, keyed by `MD5(realpath(video))`:

| File | Purpose |
| :--- | :--- |
| `<md5>.curve.json` | Final header (`file`, `path`, `src_size`, `duration`, `dolby_vision`, `dv_profile`, `max_cll`, `max_fall`, `source`, `total_points`, `max_peak_nits`, `mean_peak_nits`, `p95_peak_nits`, `peak_avg_nits`) + `"series"` array of `{"t", "p", "a", "cut"?}`. |
| `<md5>.progress.json` | Live scan heartbeat read every 2s by `cabc.lua` (`state`, `pid`, `pct`, `done`, `total`, `eta_s`, `speed`, `elapsed_s`, `time`, `error`). |
| `<md5>.partial/` | Resumable FFmpeg slices (`state.json`, `seg_NNNN.txt`, active `seg_NNNN.<pid>.tmp`, `progress.json`). Deleted on success. |
| `<md5>.lock` | Supervisor PID used to prevent duplicate concurrent scans of the same file. |
| `<md5>.log` | Detached stdout/stderr log for the scan. |
| `<md5>.failed` | Failure marker; suppresses auto-export retries for 7 days (`604800s`) unless resumable `.partial/state.json` exists or the user triggers a manual export. |

---

## 8. Configuration Reference (`auto_brightness.conf` & `cabc.conf`)

### 8.1 `script-opts/auto_brightness.conf` (prefix `"auto_brightness"`, defaults in `main.lua`)
| Option | Default | Description |
| :--- | :--- | :--- |
| `display_peak_nits` | `500.0` | Panel HDR/EDR peak luminance in nits (also synced to `target-peak`). |
| `display_id` | `1` | CoreGraphics / DisplayServices display ID. |
| `hdr_brightness` | `"500nits"` | Fallback static HDR level (`"Nnits"` or `"k/16"`). |
| `inv_tm_brightness` | `"120nits"` | Target backlight when `inverse-tone-mapping=yes`. |
| `sdr_brightness` | `"80nits"` | Target backlight for SDR playback. |
| `jump_to_sdr_on_start` | `true` | Apply `sdr_brightness` on SDR videos. |
| `remember_sdr_adjustments` | `false` | Preserve manual brightness slider changes made during SDR playback. |
| `fade` / `fade_duration` | `true` / `0.1` | 12-step async fade when restoring desktop brightness. |
| `shutdown_fade` / `shutdown_fade_duration` | `false` / `0.1` | 8-step blocking `nanosleep` fade on `mpv` quit. |
| `only_when_focused` | `true` | Only control display brightness while `mpv` is focused, configured, and non-idle. |

### 8.2 `script-opts/cabc.conf` (prefix `"cabc"`, defaults in `cabc.lua` vs current `cabc.conf`)
| Option | `cabc.lua` Default | `cabc.conf` Value | Description |
| :--- | :--- | :--- | :--- |
| `enable_hdr_cabc` | `true` | — | Master enable for CABC. |
| `disable_on_battery` | `true` | — | Automatically disengage CABC (and detach `cabc_gain.hook`) when `battery.lua` sets `user-data/battery=true` to avoid fighting `[battery]` (`glsl-shaders=""`). |
| `auto_export_hdr_curve` | `false` | — | Automatically start `hdr_analyse.py --detach` when an uncached HDR file loads. |
| `analysis_method` | `"auto"` | — | Default backend (`auto`, `dovi`, `hdr10plus`, `ffmpeg`). |
| `min_panel` | `1.0` | — | Hard floor in nits (clamped $\ge 0.1$). |
| `backlight_write_threshold` | `0.25` | `0.05` | Minimum nit change before issuing a `DisplayServices` write. |
| `show_hud` | `true` | — | Show diagnostic / scan HUD overlays. |
| `osd_update_interval` | `0.067` | — | HUD refresh interval in seconds (~15 Hz). |
| `preserve_highlights` | `true` | — | `true`: track peak (`100%`); `false`: blend peak with `avg_weight`. |
| `avg_weight` | `0.3` | — | Average luminance weight when `preserve_highlights=false`. |
| `hdr_despike_window` | `0.15` | — | Window (s) for percentile despiking. |
| `hdr_peak_percentile` | `99.995` | — | Percentile inside despike window ($\ge 99.9$ uses fast sliding max). |
| `scene_threshold_high` | `12.0` | — | Cut detection threshold in dB ($\approx 4\times$ nits). |
| `cut_confirm_samples` | `2` | — | Consecutive frames required to confirm a derived jump as a cut. |
| `cut_min_interval` | `0.3` | — | Minimum seconds between auto-detected cuts. |
| `backlight_rise_tau` | `0.15` | `0.08` | Intra-scene rise smoothing time constant (s). |
| `backlight_decay` | `10.0` | `5.0` | Maximum dimming rate in dB/s. |
| `backlight_lead_time` | `0.15` | `0.15` | Cut-bounded lookahead window (s) for intra-scene rises. |
| `runtime_smooth_tau` | `0.06` | `0.05` | 60 Hz actuator smoothing time constant (s). |
| `runtime_cut_tau_scale` | `0.4` | `0.4` | Tau multiplier when jump exceeds 30% (`0.05 * 0.4 = 20 ms`). |
| `sync_shader_ramp` | `0.0` | — | Extra shader-only lag in ms (`0` = disabled). |
| `shader_delay` | `0.0` | — | Manual shader trim (s) relative to `DisplayServices` write (`+` delays shader, `-` advances). |

---

## 9. Keybindings, Script Messages & HUD

Registered in `main.lua` via `mp.add_key_binding` + `mp.register_script_message`:

| Key | Script Message | Action |
| :--- | :--- | :--- |
| `Alt+b` | `toggle-cabc-hud` | Toggle both the live CABC diagnostic HUD and the background scan progress HUD. |
| `Ctrl+g` | `toggle-cabc-gain` | Toggle shader gain compensation (`ACTIVE` vs `BYPASSED (1.00x)` + static `hdr_brightness`). |
| `Alt+h` / `Alt+H` | `cabc-toggle-highlights` | Toggle `PRESERVE (100% True Peak)` vs `CONSISTENT (avg_weight Blended)` and recompute curve. |
| `Alt+x` | `cabc-export-metadata` | Launch detached HDR scan using `analysis_method` (`auto`: DoVi → HDR10+ → FFmpeg). |
| `Alt+X` | `cabc-export-detailed` | Force detached `ffmpeg` pixel-level `max(RGB)` scan (ignores DoVi/HDR10+ fast paths). |
| — | `auto-brightness-debug` | Print & show OSD summary of focus/VO/HDR/peak/brightness controller state. |
| — | `auto-brightness-cabc-debug` | Print & show OSD summary of shader path, CABC state, and active `glsl-shaders`. |

---

## 10. Known Limitations, Open Investigations & TODOs

### 10.1 TODO: Investigate Why `pow(2.2)` Works with `target-trc=srgb` + `target-colorspace-hint=yes`
In `mpv.conf`:
```ini
target-colorspace-hint=yes
target-colorspace-hint-strict=no
target-colorspace-hint-mode=source-dynamic
target-prim=display-p3
target-gamut=display-p3
target-trc=srgb
target-peak=500
tone-mapping=spline
```
`cabc_gain.hook` currently linearizes with `pow(c.rgb, 2.2)`, multiplies by `cabc_gain`, clamps to `[0, 1]`, and re-encodes with `pow(..., 1/2.2)`. **Open questions to investigate:**
1. **What transfer function is actually reaching `//!HOOK OUTPUT` on macOS?**
   Check `video-target-params/gamma` vs `video-out-params/gamma` at runtime across SDR, HDR10, HLG, and Dolby Vision under `vo=gpu-next` (`moltenvk` / Metal swapchain):
   - When `target-trc=srgb` drives an SDR/EDR sRGB surface, `pow(2.2)` approximates the sRGB EOTF/OETF closely (which is why brightness compensation visually tracks!), though sRGB has a linear segment below `0.04045` (`x / 12.92`) where `pow(2.2)` diverges slightly in deep shadows. Testing exact piecewise sRGB vs `pow(2.2)` may eliminate subtle near-black shadow shift under high gain (`20x–50x`).
   - If `target-colorspace-hint=yes` dynamically switches the macOS swapchain to `PQ` (`ST.2084`) on certain macOS/mpv builds, `pow(2.2)` is *not* linear light—it compresses midtones/highlights nonlinearly while still brightening them enough to mask the error unless compared A/B against native brightness. Confirm whether the swapchain stays sRGB/extended-sRGB or enters PQ mode, and whether conditional `cabc_trc` (sRGB vs PQ vs HLG) is ever triggered in practice.

### 10.2 TODO: Drive CABC from Post-Tone-Mapper Output Instead of Source Metadata
**The core limitation:** `hdr_analyse.py` measures **source** frame luminance (`PQ`/`HLG` nits in `[0, 10000]`), not **post-tone-mapper** luminance (`tone-mapping=spline`, `target-peak=500`, `hdr-contrast-recovery=0.3`).
- In scenes where the source peaks at 1,500–4,000 nits, `spline` tone-mapping compresses highlights down into `0..500` nits and shifts the midtone/highlight knee; source metadata sees `>500` nits and pegs the backlight at `500` nits, which is fine at peak, *but* in medium scenes (`200–600` nits) where `spline` compresses pixels down to e.g. `150–300` nits, tracking source nits leaves the backlight brighter than the tone-mapped frame actually needs (wasting dimming headroom and increasing black floor).
- **Why there is no clean API today:** `libplacebo` (`vo=gpu-next`) runs tone-mapping inside the GPU render pass (`pl_renderer`) and does not expose post-tone-mapped frame `max(RGB)` / `avg` back to `mpv` Lua scripts (nor does `mpv` expose `pl_frame.pts` to user shaders).
- **Possible future paths:**
  1. **Offline tone-mapper modeling in `hdr_analyse.py`**: Apply `libplacebo` (`pl_tone_map_spline` / `ffmpeg` `libplacebo` filter with matching `peak_detect=false:tonemapping=spline:target_peak=500`) inside `MAXRGB_GRAPH` before `signalstats`, so the cached `.curve.json` directly reflects post-`spline` display nits without needing runtime GPU readback!
  2. **Runtime GPU hook + async 1×1 readback / upstream `mpv` patch**: Expose post-tonemap frame stats (or `input_pts` to user shaders) directly from `vo_gpu_next` / `libplacebo`.

### 10.3 TODO: Reimplement Live Mode (Zero-Scan Playback)
Pre-scanning works cleanly once cached, but uncached files currently stay at static `hdr_brightness` until a background scan finishes.
- **Dolby Vision & HDR10+ (straightforward):** `mpv` already surfaces per-frame dynamic metadata from RPU/SEI to Lua (`video-params` / `video-out-params` fields such as `scene-max-r/g/b`, `scene-avg`, etc. — previously prototyped and archived). Reintroducing a lightweight live mode for DV and HDR10+ requires only reading those live properties on `time-pos` / `video-out-params` changes and feeding `apply_backlight_and_gain()` (accepting no `backlight_lead_time` lookahead).
- **Plain HDR10 / HLG (harder):** Plain HDR10 carries only static `MaxCLL`/`MaxFALL` in the container, with no per-frame luminance metadata. Options to investigate:
  1. **Parallel rolling lookahead worker**: Spawn a lightweight `ffmpeg` worker seeded at `time-pos` that decodes slightly ahead of playback (using `MAXRGB_GRAPH` at lower resolution, e.g. `640px`, for real-time speed) and streams `{t, p, a}` JSON lines over stdout/pipe to `cabc.lua`—naturally giving both live mode and real `backlight_lead_time` lookahead, pausing/re-seeking when the user seeks.
  2. **VapourSynth live filter (`--vf=vapoursynth`)**: Compute per-frame `max(RGB)` / `avg` inside a VapourSynth script and attach frame props or send via UDP/pipe to `cabc.lua` (trade-off: forces CPU frame copy/filter graph and can break zero-copy `videotoolbox` hardware decoding + `vo=gpu-next` direct presentation).
