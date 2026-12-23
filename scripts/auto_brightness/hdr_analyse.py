#!/usr/bin/env python3
"""
hdr_analyse.py
Per-frame HDR brightness analyser for mpv (feeds cabc.lua).

Backends, tried in this order (override with --method):
  1. Dolby Vision   dovi_tool reads RPU L1 max/avg PQ + scene cuts straight from
                    the HEVC bitstream (~3 s, no decoding).
  2. HDR10+         hdr10plus_tool reads dynamic MaxScl / AverageRGB (~3 s).
  3. FFmpeg         decodes the video and measures max(R,G,B) per frame. This is
                    the same quantity Dolby L1 reports, so all three backends
                    are comparable. Long files on software-decoded codecs are
                    decoded in resumable slices.

Scene cuts come from the bitstream where available, otherwise they are derived
from the luminance series itself (see _derive_scene_cuts).

Output (one file):
  ~/.config/mpv/cache/scripts/hdr_analysis/<md5>.curve.json

  A short header followed by the per-frame series, one compact point per line:
      {"t": seconds, "p": peak_nits, "a": avg_nits[, "cut": true]}
  "cut" is only written on cut frames (cabc.lua treats a missing key as false).
  cabc.lua's try_load_curve() REQUIRES `series`; src_size is LOAD-BEARING for
  the cache check in main() and in cabc.lua -- do not rename either.
"""

import argparse
import collections
import hashlib
import json
import math
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

sys.pycache_prefix = str(Path.home() / ".config" / "mpv" / "cache" / "__pycache__")

# ── Paths / tools ─────────────────────────────────────────────────────────────

CACHE_DIR = Path.home() / ".config" / "mpv" / "cache" / "scripts" / "hdr_analysis"

DOVI_TOOL      = shutil.which("dovi_tool")      or "/opt/homebrew/bin/dovi_tool"
HDR10PLUS_TOOL = shutil.which("hdr10plus_tool") or "/opt/homebrew/bin/hdr10plus_tool"
FFMPEG         = shutil.which("ffmpeg")         or "/opt/homebrew/bin/ffmpeg"
FFPROBE        = shutil.which("ffprobe")        or "/opt/homebrew/bin/ffprobe"

# Codecs (ffprobe codec_name) forced to SOFTWARE decode. VideoToolbox advertises
# AV1 on M1/M2 but fails at runtime (per-packet retry loop), so skip it there.
HWDEC_BLACKLIST = {"av1"}
# Explicit software decoder per blacklisted codec (passed as -c:v before -i);
# stops ffmpeg's native AV1 decoder from trying to negotiate videotoolbox_vld.
SW_DECODER_OVERRIDE = {"av1": "libdav1d"}

# ── Scan settings ─────────────────────────────────────────────────────────────
ANALYSIS_WIDTH  = 1920    # px. Frames are point-sampled at this width before max(RGB);
                          # 640 missed ~1 in 5 small highlights by >10%, 1920 almost none.
SEGMENT_SEC     = float(os.environ.get("HDR_SEGMENT_SEC", 300))   # resumable slice length (s)
SEGMENT_OVERLAP = 0.5     # s of overlap between slices (deduplicated on merge)
SEGMENT_TRIES   = 3       # attempts per slice inside one worker run
WORKERS         = 2       # parallel ffmpeg processes (2 x 4 threads measured ~16% faster than 1 x 8)
NICE_LEVEL      = 10      # ffmpeg runs at lower priority so playback stays smooth
MAX_RESTARTS    = 10      # supervisor restarts of a crashed worker
EXIT_FAILED     = 3       # worker: definitive failure, supervisor must not restart
EXIT_RESUME     = 75      # worker: incomplete, progress saved, safe to restart

# The ffmpeg graph below always ends in 10-bit limited-range YUV (whatever the
# source depth/range was), so these are constants.
SIG_BLACK, SIG_WHITE = 64.0, 940.0

# One pass, three stages: (1) downscale to at most ANALYSIS_WIDTH px wide with
# nearest-neighbour (never upscaling smaller sources), (2) convert to non-linear
# RGB with the BT.2020 matrix (forced, because HDR is always BT.2020 and
# untagged files would otherwise default to BT.601), (3) per-pixel max(R,G,B)
# via two `lighten` blends, then signalstats gives the frame's max and mean.
# This matches Dolby L1 max_pq/avg_pq; plain luma would under-read saturated
# highlights (full red: luma 0.26 PQ vs max(RGB) ~1.0 PQ).
MAXRGB_GRAPH = (
    "[0:v:0]scale='min(iw,{width})':-1:flags=neighbor,setparams=colorspace=bt2020nc,"
    "format=gbrp10le,extractplanes=r+g+b[r][g][b];"
    "[r][g]blend=all_mode=lighten[rg];"
    "[rg][b]blend=all_mode=lighten,format=yuv420p10le,"
    "signalstats,metadata=print:file={meta}[o]"
)


# ── Small helpers ─────────────────────────────────────────────────────────────

def codec_hwdec_disabled(codec: str) -> bool:
    return codec.lower() in HWDEC_BLACKLIST


def sw_decoder_args(codec: str) -> list:
    dec = SW_DECODER_OVERRIDE.get(codec.lower()) if codec_hwdec_disabled(codec) else None
    if not dec:
        return []
    # dav1d: don't synthesise film grain (cheaper, irrelevant for max/avg luminance).
    return ["-c:v", dec] + (["-export_side_data", "film_grain"] if dec == "libdav1d" else [])


def pq_to_nits(pq: float) -> float:
    """ST.2084 EOTF: PQ signal (0-1) -> cd/m2."""
    if pq <= 0:
        return 0.0
    m1, m2 = 0.1593017578125, 78.84375
    c1, c2, c3 = 0.8359375, 18.8515625, 18.6875
    p = pq ** (1.0 / m2)
    den = c2 - c3 * p
    if den <= 0:
        return 10000.0
    return 10000.0 * (max(p - c1, 0.0) / den) ** (1.0 / m1)


def hlg_to_nits(sig: float, peak: float = 1000.0) -> float:
    """HLG signal (0-1) -> cd/m2 on a nominal 1000-nit display (BT.2100 OOTF,
    system gamma 1.2). Sanity check: signal 0.75 -> ~201 nits (203 ref white)."""
    if sig <= 0:
        return 0.0
    a, b, c = 0.17883277, 0.28466892, 0.55991073
    scene = sig * sig / 3.0 if sig <= 0.5 else (math.exp((sig - c) / a) + b) / 12.0
    return peak * scene ** 1.2


def _sig4(x: float) -> float:
    """4 significant figures (>= the old 0.1-nit precision above 100 nits and
    much finer below); values under 0.01 nit are written as 0."""
    return float(f"{x:.4g}") if x >= 0.01 else 0.0


def _stats(series: list) -> dict:
    """max / mean / p95 of per-frame peaks, and the max per-frame average."""
    peaks = sorted(s["p"] for s in series)
    n = len(peaks)
    return {
        "max_peak_nits":  round(peaks[-1], 1),
        "mean_peak_nits": round(sum(peaks) / n, 1),
        "p95_peak_nits":  round(peaks[round(0.95 * (n - 1))], 1),
        "peak_avg_nits":  round(max(s["a"] for s in series), 1),
    }


def file_md5(path: str) -> str:
    """MD5 of the resolved path string; must match get_path_md5 in cabc.lua."""
    return hashlib.md5(str(Path(path).resolve()).encode()).hexdigest()


def cache_path_curve(video: str) -> Path:
    return CACHE_DIR / f"{file_md5(video)}.curve.json"


def cache_path_failed(video: str) -> Path:
    return CACHE_DIR / f"{file_md5(video)}.failed"


def _unlink(path) -> None:
    try:
        Path(path).unlink()
    except OSError:
        pass


def _run(cmd: list, timeout: int):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        print(f"[!] {Path(cmd[0]).name} timed out after {timeout}s")
        return None


# ── Probe ─────────────────────────────────────────────────────────────────────

def probe_video(video: str) -> dict:
    """fps, duration, codec, transfer, Dolby Vision profile, MaxCLL/MaxFALL."""
    info = {"fps": 24.0, "duration": None, "codec": "", "transfer": "",
            "is_dovi": False, "dovi_profile": None, "max_cll": None, "max_fall": None}
    res = _run([FFPROBE, "-v", "quiet", "-print_format", "json", "-show_format",
                "-show_streams", "-select_streams", "v:0", video], 15)
    try:
        data = json.loads(res.stdout)
        stream = data.get("streams", [{}])[0]
        fmt = data.get("format", {})
    except Exception:
        return info

    try:
        num, _, den = (stream.get("r_frame_rate") or "24/1").partition("/")
        if float(den or 1) > 0:
            info["fps"] = float(num) / float(den or 1)
    except ValueError:
        pass

    for src in (stream.get("duration"), fmt.get("duration")):
        try:
            info["duration"] = float(src)
            break
        except (TypeError, ValueError):
            pass
    else:
        parts = (stream.get("tags", {}).get("DURATION") or "").split(":")
        if len(parts) == 3:
            try:
                info["duration"] = float(parts[0]) * 3600 + float(parts[1]) * 60 + float(parts[2])
            except ValueError:
                pass

    info["codec"] = stream.get("codec_name", "") or ""
    info["transfer"] = stream.get("color_transfer", "") or ""   # smpte2084 / arib-std-b67

    for sd in stream.get("side_data_list", []):
        kind = sd.get("side_data_type")
        if kind == "DOVI configuration record":
            info["is_dovi"] = True
            info["dovi_profile"] = sd.get("dv_profile")
        elif kind == "Content light level metadata":
            info["max_cll"] = sd.get("max_content")
            info["max_fall"] = sd.get("max_average")

    # Some muxers only carry MaxCLL/MaxFALL as tags.
    for k, v in {**fmt.get("tags", {}), **stream.get("tags", {})}.items():
        k = k.upper().replace("_", "")
        for key, name in (("max_cll", "MAXCLL"), ("max_fall", "MAXFALL")):
            if info[key] is None and name in k:
                try:
                    info[key] = float(v)
                except ValueError:
                    pass
    return info


# ── Output ────────────────────────────────────────────────────────────────────

def commit(series: list, source: str, video: str, info: dict, t_start: float) -> bool:
    """Sanity-check, write the single cache file atomically, print a summary."""
    if not series:
        print("[!] Backend produced no data.")
        return False

    st = _stats(series)
    print(f"[Peak] max={st['max_peak_nits']:.1f}n mean={st['mean_peak_nits']:.1f}n "
          f"p95={st['p95_peak_nits']:.1f}n")

    p = Path(video).resolve()
    hdr = {"file": p.name, "path": str(p), "src_size": p.stat().st_size}
    if info.get("duration") is not None:
        hdr["duration"] = round(info["duration"], 3)
    hdr["dolby_vision"] = info["is_dovi"]
    if info.get("dovi_profile") is not None:
        hdr["dv_profile"] = info["dovi_profile"]
    for k in ("max_cll", "max_fall"):
        if info.get(k) is not None:
            hdr[k] = info[k]
    hdr.update(source=source, total_points=len(series), **st)

    out = cache_path_curve(video)
    tmp = out.with_suffix(".json.tmp")
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            f.write("{\n")
            for k, v in hdr.items():
                f.write(f"  {json.dumps(k)}: {json.dumps(v)},\n")
            f.write('  "series": [\n')
            last = len(series) - 1
            for i, s in enumerate(series):
                cut = ',"cut":true' if s.get("cut") else ""
                f.write(f'    {{"t":{s["t"]},"p":{_sig4(s["p"])},"a":{_sig4(s["a"])}{cut}}}'
                        f'{"," if i != last else ""}\n')
            f.write("  ]\n}\n")
        tmp.replace(out)
    except Exception:
        _unlink(tmp)
        raise

    print(f"[OK] {source}: {len(series):,} frames in {time.time() - t_start:.1f}s -> {out}")
    return True


# ── Scene cuts (derived, ffmpeg backend only) ─────────────────────────────────

def _derive_scene_cuts(series: list, avg_thresh: float = 0.20,
                       peak_thresh: float = 0.50, min_gap_sec: float = 0.4) -> int:
    """Marks cut=True where avg or peak jumps sharply versus the previous frame
    (relative change, floored at 2 nits so near-black noise doesn't count).
    Cheap replacement for a second ffmpeg scene-detect decode. A false cut only
    resets smoothing a frame early; a missed cut costs one frame of smoothing."""
    series[0]["cut"] = True
    last_cut_t = series[0]["t"]
    for prev, cur in zip(series, series[1:]):
        if cur["t"] - last_cut_t < min_gap_sec:
            continue
        a_jump = abs(cur["a"] - prev["a"]) / max(prev["a"], 2.0)
        p_jump = abs(cur["p"] - prev["p"]) / max(prev["p"], 2.0)
        if a_jump > avg_thresh or p_jump > peak_thresh:
            cur["cut"] = True
            last_cut_t = cur["t"]
    return sum(1 for s in series if s["cut"])


# ── Backend 1: Dolby Vision RPU ───────────────────────────────────────────────

def run_fast_dovi(video: str, fps: float, info: dict) -> bool:
    if not os.path.exists(DOVI_TOOL):
        return False
    print("[*] Dolby Vision detected -> reading RPU L1 via dovi_tool...")
    t0 = time.time()

    with tempfile.TemporaryDirectory(prefix="dovi_cabc_") as tmp:
        rpu, l1, scenes = (os.path.join(tmp, n) for n in ("rpu.bin", "l1.json", "scenes.json"))

        r = _run([DOVI_TOOL, "extract-rpu", "-i", video, "-o", rpu], 180)
        if not r or r.returncode != 0 or not os.path.exists(rpu) or os.path.getsize(rpu) == 0:
            print(f"[!] dovi_tool extract-rpu failed: {(r.stderr or r.stdout).strip() if r else ''}")
            return False
        r = _run([DOVI_TOOL, "export", "-i", rpu, "-l", f"level1={l1}",
                  "-d", f"scenes={scenes}", "-f", "json"], 180)
        if not r or r.returncode != 0 or not os.path.exists(l1):
            print(f"[!] dovi_tool export failed: {r.stderr.strip() if r else ''}")
            return False

        with open(l1) as f:
            l1_data = json.load(f)
        cuts = set()
        if os.path.exists(scenes):
            with open(scenes) as f:
                cuts = {int(line) for line in f if line.strip().isdigit()}

    series = []
    for item in l1_data:
        idx = item["frame"]
        max_pq = item["max_pq"] / 4095.0
        # If avg_pq is missing, fall back to max_pq so a partial RPU doesn't
        # pull the blended target toward black.
        avg_pq = item.get("avg_pq", item["max_pq"]) / 4095.0
        series.append({"t": round(idx / fps, 3),
                       "p": pq_to_nits(max_pq), "a": pq_to_nits(avg_pq),
                       "cut": idx == 0 or idx in cuts})
    print(f"[*] {len(cuts):,} native scene cuts.")
    return commit(series, "Dolby Vision RPU (dovi_tool)", video, info, t0)


# ── Backend 2: HDR10+ ─────────────────────────────────────────────────────────

def run_fast_hdr10plus(video: str, fps: float, info: dict) -> bool:
    if not os.path.exists(HDR10PLUS_TOOL):
        return False

    with tempfile.TemporaryDirectory(prefix="hdr10p_cabc_") as tmp:
        probe_out, full_out = os.path.join(tmp, "probe.json"), os.path.join(tmp, "full.json")
        # Cheap 50-frame probe first so plain HDR10 files fail fast.
        r = _run([HDR10PLUS_TOOL, "extract", "-i", video, "-l", "50", "-o", probe_out], 30)
        if not r or r.returncode != 0 or not os.path.exists(probe_out):
            return False

        print("[*] HDR10+ dynamic metadata detected -> reading via hdr10plus_tool...")
        t0 = time.time()
        r = _run([HDR10PLUS_TOOL, "extract", "-i", video, "-o", full_out], 180)
        if not r or r.returncode != 0 or not os.path.exists(full_out):
            return False
        with open(full_out) as f:
            data = json.load(f)

    frames = data.get("JSON") or data.get("frames") or []
    series = []
    for idx, fr in enumerate(frames):
        lum = fr.get("LuminanceParameters", {})
        max_scl = lum.get("MaxScl") or [203.0]
        series.append({"t": round(idx / fps, 3),
                       "p": float(max(max_scl)),
                       "a": float(lum.get("AverageRGB", 100.0)),
                       "cut": idx == 0 or fr.get("SceneFrameIndex", 1) == 0})
    return commit(series, "HDR10+ (hdr10plus_tool)", video, info, t0)


# ── Backend 3: FFmpeg max(RGB) ────────────────────────────────────────────────

def _parse_signalstats(path: str) -> list:
    """Parses `metadata=print` output into [(t, yavg, ymax)]. Line based, so the
    order of the keys inside a frame block doesn't matter."""
    out, t, yavg, ymax = [], None, None, None
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            if line.startswith("frame:"):
                t, yavg, ymax = float(line.rsplit("pts_time:", 1)[1]), None, None
            elif line.startswith("lavfi.signalstats.YAVG="):
                yavg = float(line.split("=", 1)[1])
            elif line.startswith("lavfi.signalstats.YMAX="):
                ymax = float(line.split("=", 1)[1])
            else:
                continue
            if yavg is not None and ymax is not None and t is not None:
                out.append((t, yavg, ymax))
                yavg = ymax = None
    return out


def _ffmpeg_cmd(video: str, codec: str, meta: str, start=None, span=None, threads=None) -> list:
    cmd = [FFMPEG, "-nostdin", "-reinit_filter", "0",
           "-hwaccel", "none" if codec_hwdec_disabled(codec) else "videotoolbox"]
    if threads:
        cmd += ["-threads", str(threads)]
    cmd += sw_decoder_args(codec)
    if start is not None:
        # -ss/-t before -i: fast input seek, and the segment decodes only its span.
        cmd += ["-ss", f"{start:.3f}"]
        if span is not None:
            cmd += ["-t", f"{span:.3f}"]
    return cmd + ["-i", video, "-filter_complex", MAXRGB_GRAPH.format(meta=meta, width=ANALYSIS_WIDTH),
                  "-map", "[o]", "-an", "-sn", "-dn", "-f", "null", "-"]


# ── Resumable segmented extraction ────────────────────────────────────────────
# The file is cut into SEGMENT_SEC slices. Every finished slice is stored in
#   <cache>/<md5>.partial/seg_NNNN.txt
# so a crash, a kill, or closing mpv only loses the slices that were in flight.
# A new run picks up exactly where the last one stopped.

class _Incomplete(Exception):
    """Some segments could not be finished; progress is saved, a retry can resume."""


_ACTIVE = set()
_ACTIVE_LOCK = threading.Lock()


def _kill_active() -> None:
    with _ACTIVE_LOCK:
        procs = list(_ACTIVE)
    for p in procs:
        try:
            p.kill()
        except OSError:
            pass


def _lower_priority() -> None:
    try:
        os.nice(NICE_LEVEL)
    except OSError:
        pass


def _partial_dir(video: str) -> Path:
    return CACHE_DIR / f"{file_md5(video)}.partial"


def _count_done(video: str) -> int:
    d = _partial_dir(video)
    return len(list(d.glob("seg_*.txt"))) if d.is_dir() else 0


def _segment_plan(duration):
    if not duration:
        return [(0.0, None)]
    n = max(1, math.ceil(duration / SEGMENT_SEC))
    return [(i * SEGMENT_SEC, None if i == n - 1 else SEGMENT_SEC + SEGMENT_OVERLAP)
            for i in range(n)]


def _prepare_partial(video: str, info: dict, fresh: bool) -> Path:
    d = _partial_dir(video)
    d.mkdir(parents=True, exist_ok=True)
    state = {"src_size": Path(video).stat().st_size, "width": ANALYSIS_WIDTH,
             "segment_sec": SEGMENT_SEC, "duration": round(info.get("duration") or 0.0, 3)}
    sp = d / "state.json"
    try:
        with open(sp, "r", encoding="utf-8") as f:
            old = json.load(f)
    except (OSError, ValueError):
        old = None
    if fresh or old != state:
        if old is not None and not fresh:
            print("[*] Saved progress belongs to a different file/settings; starting over.")
        for f in list(d.glob("seg_*")):
            _unlink(f)
        with open(sp, "w", encoding="utf-8") as f:
            json.dump(state, f)
    for f in d.glob("*.tmp"):          # leftovers of a killed run
        _unlink(f)
    return d


def _run_segment(video, codec, d, idx, start, span, threads):
    """One ffmpeg process for one slice. Returns the frame count, or None."""
    final = d / f"seg_{idx:04d}.txt"
    tmp = d / f"seg_{idx:04d}.{os.getpid()}.tmp"
    timeout = max(900.0, (span or SEGMENT_SEC) * 6.0)
    cmd = _ffmpeg_cmd(video, codec, str(tmp), start, span, threads)
    cmd[2:2] = ["-loglevel", "error"]
    p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.PIPE, text=True, preexec_fn=_lower_priority)
    with _ACTIVE_LOCK:
        _ACTIVE.add(p)
    try:
        _, err = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        p.kill()
        p.communicate()
        print(f"[!]   segment {idx + 1} timed out after {timeout:.0f}s")
        _unlink(tmp)
        return None
    finally:
        with _ACTIVE_LOCK:
            _ACTIVE.discard(p)
    if p.returncode != 0 or not tmp.exists() or tmp.stat().st_size == 0:
        print(f"[!]   segment {idx + 1} failed (exit {p.returncode}) {(err or '').strip()[-200:]}")
        _unlink(tmp)
        return None
    frames = len(_parse_signalstats(str(tmp)))
    if frames == 0:
        _unlink(tmp)
        return None
    tmp.replace(final)                 # atomic: a segment file is always complete
    return frames


def _extract_resumable(video: str, codec: str, info: dict, workers=None, fresh=False):
    plan = _segment_plan(info.get("duration"))
    d = _prepare_partial(video, info, fresh)
    total = len(plan)
    hw = not codec_hwdec_disabled(codec)
    workers = 1 if hw else max(1, workers or WORKERS)
    threads = None if hw else max(1, (os.cpu_count() or 4) // workers)

    todo = [i for i in range(total) if not (d / f"seg_{i:04d}.txt").exists()]
    if total - len(todo):
        print(f"[*] Resuming: {total - len(todo)}/{total} segments already saved.")
    print(f"[*] {len(todo)} segment(s) to decode: {workers} worker(s) x "
          f"{threads or 'auto'} threads, {ANALYSIS_WIDTH}px wide, nice {NICE_LEVEL}.")

    t0, finished, failed = time.time(), 0, []
    lock = threading.Lock()

    def work(i):
        for attempt in range(1, SEGMENT_TRIES + 1):
            ts = time.time()
            n = _run_segment(video, codec, d, i, plan[i][0], plan[i][1], threads)
            if n:
                return i, n, time.time() - ts
            print(f"[!]   segment {i + 1}: attempt {attempt}/{SEGMENT_TRIES} failed")
        return i, None, 0.0

    if todo:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for fut in as_completed([pool.submit(work, i) for i in todo]):
                i, n, secs = fut.result()
                with lock:
                    if n is None:
                        failed.append(i)
                        continue
                    finished += 1
                    left = len(todo) - finished - len(failed)
                    eta = (time.time() - t0) / finished * left
                    done_total = total - len(todo) + finished
                    print(f"[*]   segment {i + 1}/{total} done ({n:,} frames, {secs:.0f}s) "
                          f"- {done_total}/{total} saved, ETA {eta / 60:.0f} min", flush=True)
                    try:
                        with open(d / "progress.json", "w", encoding="utf-8") as f:
                            json.dump({"done": done_total, "total": total,
                                       "eta_s": round(eta), "time": int(time.time())}, f)
                    except OSError:
                        pass
    if failed:
        raise _Incomplete(f"{len(failed)} segment(s) failed: {sorted(x + 1 for x in failed)}")

    merged = []
    for i, (start, _) in enumerate(plan):
        merged += [(t + start, a, m) for (t, a, m) in _parse_signalstats(str(d / f"seg_{i:04d}.txt"))]
    merged.sort(key=lambda x: x[0])
    min_dt = max(0.002, 0.4 / max(info.get("fps") or 24.0, 1.0))
    deduped = []
    for row in merged:                 # drop the SEGMENT_OVERLAP double-counted frames
        if not deduped or (row[0] - deduped[-1][0]) >= min_dt:
            deduped.append(row)
    return deduped


def run_fast_hdr_ffmpeg(video: str, info: dict, workers=None, no_scdet=False, fresh=False) -> bool:
    if not Path(FFMPEG).exists():
        return False
    codec = info["codec"]
    print("[*] Running FFmpeg max(RGB) analysis...")
    t0 = time.time()

    if codec_hwdec_disabled(codec):
        print(f"[*] Codec '{codec}' is on the HWDEC_BLACKLIST -> software decode.")

    raw = _extract_resumable(video, codec, info, workers, fresh)
    if not raw:
        print("[!] FFmpeg pass produced no data.")
        return False

    # HLG and PQ both normalise to 0-1 first; only the transfer curve differs.
    to_nits = hlg_to_nits if info["transfer"] == "arib-std-b67" else pq_to_nits
    span = SIG_WHITE - SIG_BLACK
    series = [{"t": round(t, 3),
               "p": to_nits(max(0.0, (ymax - SIG_BLACK) / span)),
               "a": to_nits(max(0.0, (yavg - SIG_BLACK) / span)),
               "cut": False} for (t, yavg, ymax) in raw]

    if not no_scdet:
        print(f"[*] Derived {_derive_scene_cuts(series):,} scene cuts from the series.")
    ok = commit(series, f"ffmpeg max(RGB) pass ({ANALYSIS_WIDTH}px)", video, info, t0)
    if ok:
        shutil.rmtree(_partial_dir(video), ignore_errors=True)
    return ok


# ── Status / progress (read by cabc.lua) ──────────────────────────────────────

def _status_path(video: str) -> Path:
    return CACHE_DIR / f"{file_md5(video)}.progress.json"


def _log_path(video: str) -> Path:
    return CACHE_DIR / f"{file_md5(video)}.log"


def _write_status(video: str, **fields) -> None:
    """Atomic write of <md5>.progress.json. None values are dropped."""
    fields["time"] = time.time()
    p = _status_path(video)
    tmp = p.with_name(p.name + ".tmp")
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({k: v for k, v in fields.items() if v is not None}, f)
        tmp.replace(p)
    except OSError:
        pass


def _tail_pts(path: Path) -> float:
    """Last pts_time written so far into a slice's (still growing) metadata file."""
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - 8192))
            data = f.read()
    except OSError:
        return 0.0
    i = data.rfind(b"pts_time:")
    if i < 0:
        return 0.0
    j = k = i + 9
    while k < len(data) and data[k:k + 1] in b"0123456789.":
        k += 1
    try:
        return float(data[j:k])
    except ValueError:
        return 0.0


def _notify(title: str, text: str) -> None:
    if sys.platform != "darwin":
        return
    try:
        subprocess.run(["osascript", "-e",
                        f"display notification {json.dumps(text, ensure_ascii=False)} "
                        f"with title {json.dumps(title, ensure_ascii=False)}"],
                       capture_output=True, timeout=5)
    except Exception:
        pass


class _Progress:
    """Turns the saved slices plus the growing slice files into a smooth percentage,
    speed and ETA, and publishes them as JSON."""

    def __init__(self, video: str):
        self.video = video
        self.t0 = time.time()
        self.base = None
        self.samples = collections.deque()

    def _snapshot(self):
        d = _partial_dir(self.video)
        try:
            with open(d / "state.json", "r", encoding="utf-8") as f:
                st = json.load(f)
        except (OSError, ValueError):
            return None
        dur = float(st.get("duration") or 0)
        seg = float(st.get("segment_sec") or SEGMENT_SEC)
        if dur <= 0:
            return None
        total = max(1, math.ceil(dur / seg))
        done, nfiles = 0.0, 0
        for i in range(total):
            if (d / f"seg_{i:04d}.txt").exists():
                done += min(seg, dur - i * seg)
                nfiles += 1
        for f in d.glob("seg_*.tmp"):
            done += min(seg, _tail_pts(f))
        return min(dur, done), dur, nfiles, total

    def write(self, phase: str, error=None) -> None:
        fields = {"state": phase, "pid": os.getpid(), "error": error,
                  "elapsed_s": round(time.time() - self.t0)}
        snap = self._snapshot()
        if snap:
            media, dur, nfiles, total = snap
            now = time.time()
            if self.base is None:
                self.base = (now, media)
            self.samples.append((now, media))
            while self.samples and now - self.samples[0][0] > 120:
                self.samples.popleft()
            w0, m0 = self.samples[0]
            rate = None
            if now - w0 >= 20:
                rate = (media - m0) / (now - w0)
            elif now - self.base[0] >= 10:
                rate = (media - self.base[1]) / (now - self.base[0])
            fields.update(pct=round(100.0 * media / dur, 1), done=nfiles, total=total)
            if rate and rate > 0.05:
                fields["eta_s"] = round((dur - media) / rate)
                fields["speed"] = round(rate, 2)
            if nfiles >= total and phase == "running":
                fields["state"] = "finalizing"
        _write_status(self.video, **fields)


# ── Supervisor: restart the worker after a crash and carry on ─────────────────

def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def _running_pid(video: str):
    try:
        other = int((CACHE_DIR / f"{file_md5(video)}.lock").read_text().strip())
    except (OSError, ValueError):
        return None
    return other if other != os.getpid() and _pid_alive(other) else None


def launch_detached(video: str, args) -> int:
    """Start the scan as an independent background process (own session, own log)
    and return at once. Closing mpv / the terminal does not stop it."""
    other = _running_pid(video)
    if other:
        print(f"[*] A scan of this file is already running (pid {other}).")
        return 0
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    _write_status(video, state="starting", pid=os.getpid())
    cmd = [sys.executable, "-B", os.path.abspath(__file__), video, "--notify", "--method", args.method]
    if args.no_scdet:
        cmd.append("--no-scdet")
    if args.workers:
        cmd += ["--workers", str(args.workers)]
    if args.force:
        cmd.append("--force")
    if args.fresh:
        cmd.append("--fresh")
    log = open(_log_path(video), "w", encoding="utf-8")
    p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                         start_new_session=True, close_fds=True)
    print(f"[*] Scan started in the background (pid {p.pid}). Log: {_log_path(video)}")
    return 0


def supervise(video: str, args) -> int:
    other = _running_pid(video)
    if other:
        print(f"[!] Another analysis of this file is already running (pid {other}).")
        return 1
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    lock = CACHE_DIR / f"{file_md5(video)}.lock"
    lock.write_text(str(os.getpid()))

    base = [sys.executable, "-B", os.path.abspath(__file__), video, "--worker",
            "--method", args.method]
    if args.no_scdet:
        base.append("--no-scdet")
    if args.workers:
        base += ["--workers", str(args.workers)]
    if args.force or args.fresh:
        base.append("--force")

    child = {"p": None}
    phase = {"v": "starting"}
    prog = _Progress(video)
    stop = threading.Event()

    def _beat():
        while not stop.is_set():
            prog.write(phase["v"])
            stop.wait(2.0)
    hb = threading.Thread(target=_beat, daemon=True)
    hb.start()

    def _stop(*_):
        p = child["p"]
        if p and p.poll() is None:
            p.terminate()
        raise KeyboardInterrupt()
    signal.signal(signal.SIGTERM, _stop)

    final = ("failed", "Scan did not finish")
    restarts, stalls, last_done = 0, 0, _count_done(video)
    first = True
    try:
        while True:
            cmd = base + (["--fresh"] if (first and args.fresh) else [])
            first = False
            phase["v"] = "running"
            child["p"] = subprocess.Popen(cmd)
            rc = child["p"].wait()
            if rc == 0:
                final = ("done", None)
                return 0
            if rc == EXIT_FAILED:
                final = ("failed", f"Scan failed (see {_log_path(video).name})")
                return 1
            restarts += 1
            done = _count_done(video)
            stalls = 0 if done > last_done else stalls + 1
            last_done = done
            if restarts > MAX_RESTARTS or stalls >= 3:
                print(f"[!] Giving up after {restarts} restart(s); {done} segment(s) kept for next time.")
                final = ("failed", f"Gave up after {restarts} restarts; {done} segment(s) saved")
                return 1
            phase["v"] = "restarting"
            print(f"[!] Worker stopped (exit {rc}). Restarting in {min(30, 2 * restarts)}s "
                  f"({restarts}/{MAX_RESTARTS}); {done} segment(s) already saved.", flush=True)
            time.sleep(min(30, 2 * restarts))
    except KeyboardInterrupt:
        print("[!] Interrupted; saved segments are kept.")
        final = ("failed", "Interrupted; progress saved")
        return 1
    finally:
        stop.set()
        hb.join(3)
        state, err = final
        if state == "done":
            _write_status(video, state="done", pct=100.0, pid=os.getpid(),
                          elapsed_s=round(time.time() - prog.t0))
        else:
            prog.write("failed", err)
        _unlink(lock)
        if args.notify:
            name = Path(video).name
            _notify("HDR scan finished" if state == "done" else "HDR scan stopped",
                    f"{name}" if state == "done" else f"{name}: {err}")


# ── Main ──────────────────────────────────────────────────────────────────────

def main():
    ap = argparse.ArgumentParser(description="HDR brightness analyser for mpv / cabc.lua")
    ap.add_argument("video", help="Path to HDR video file")
    ap.add_argument("--force", action="store_true", help="Re-analyse even if cache exists "
                    "(saved partial progress is still reused)")
    ap.add_argument("--fresh", action="store_true", help="Also discard saved partial progress")
    ap.add_argument("--no-scdet", action="store_true",
                    help="ffmpeg backend: don't derive scene cuts (all cut=False)")
    ap.add_argument("--workers", "--chunks", type=int, default=None, dest="workers",
                    help=f"Parallel ffmpeg processes for software-decoded files (default {WORKERS})")
    ap.add_argument("--method", choices=["auto", "dovi", "hdr10plus", "ffmpeg"], default="auto",
                    help="Force a backend instead of the dovi -> hdr10plus -> ffmpeg chain")
    ap.add_argument("--detach", action="store_true",
                    help="Start the scan as an independent background process and return immediately")
    ap.add_argument("--notify", action="store_true", help=argparse.SUPPRESS)
    ap.add_argument("--worker", action="store_true", help=argparse.SUPPRESS)
    args = ap.parse_args()
    fail = EXIT_FAILED if args.worker else 1

    video = str(Path(args.video).resolve())
    if not Path(video).exists():
        print(f"[!] File not found: {video}")
        sys.exit(fail)

    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    if not args.worker:
        if args.detach:
            sys.exit(launch_detached(video, args))
        sys.exit(supervise(video, args))

    def _term(*_):
        _kill_active()
        os._exit(143)
    signal.signal(signal.SIGTERM, _term)

    out_curve, failed = cache_path_curve(video), cache_path_failed(video)

    def done():
        _unlink(failed)
        sys.exit(0)

    if args.force:
        _unlink(failed)
    elif out_curve.exists():
        # Same key (src_size) cabc.lua's try_load_curve checks.
        try:
            with open(out_curve, "r", encoding="utf-8") as f:
                cached = json.load(f)
            if cached.get("series") and cached.get("src_size") == Path(video).stat().st_size:
                print(f"[OK] Already analysed: {out_curve}")
                print(f"[Peak] max={cached.get('max_peak_nits', 0):.1f}n "
                      f"mean={cached.get('mean_peak_nits', 0):.1f}n "
                      f"p95={cached.get('p95_peak_nits', 0):.1f}n   (--force to redo)")
                done()
            print("[*] Cache stale (source size changed). Re-analysing...")
        except (OSError, ValueError):
            pass

    info = probe_video(video)
    print(f"[*] FPS={info['fps']:.3f} Duration={info['duration']} Codec={info['codec']} "
          f"Transfer={info['transfer'] or '?'} DOVI={info['is_dovi']}")

    method = args.method
    if method in ("auto", "dovi"):
        if info["is_dovi"]:
            if run_fast_dovi(video, info["fps"], info):
                done()
        elif method == "dovi":
            print("[!] --method dovi requested but this file has no Dolby Vision RPU.")
            sys.exit(fail)

    # hdr10plus_tool only understands HEVC.
    if method == "hdr10plus" or (method == "auto" and info["codec"] == "hevc"):
        if run_fast_hdr10plus(video, info["fps"], info):
            done()
        elif method == "hdr10plus":
            print("[!] --method hdr10plus requested but no HDR10+ metadata was found.")
            sys.exit(fail)

    if method in ("auto", "ffmpeg"):
        try:
            if run_fast_hdr_ffmpeg(video, info, args.workers, args.no_scdet, args.fresh):
                done()
        except _Incomplete as e:
            print(f"[!] Scan incomplete: {e}. Progress saved; it will resume.")
            sys.exit(EXIT_RESUME)
        if method == "ffmpeg":
            print("[!] --method ffmpeg requested but the pass failed.")
            sys.exit(fail)

    print(f"[!] All extraction pipelines failed for {video}")
    try:
        with open(failed, "w", encoding="utf-8") as f:
            json.dump({"time": time.time(), "path": video,
                       "error": "All extraction pipelines failed"}, f)
    except OSError:
        pass
    sys.exit(fail)


if __name__ == "__main__":
    main()
