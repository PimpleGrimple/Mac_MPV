#!/usr/bin/env python3
"""
hdr_analyse.py
Per-frame brightness analyser for mpv / cabc.lua.

Two focused pipelines:
  1. placebo (HDR: HDR10, HLG, HDR10+, Dolby Vision):
     Measures actual post-tone-map (`spline`) display luminance via
     VapourSynth + libvs_placebo (with per-frame DolbyVisionRPU + native
     dovi_tool scene cuts for DV), matching mpv's [HDR] profile.
  2. ffmpeg (SDR: BT.709 / gamma 2.2):
     Streams per-frame max(R,G,B) and avg(R,G,B) via ffmpeg signalstats
     directly over stdout (zero temp files).

Archived fast/metadata-only HDR backups (dovi_tool L1, hdr10plus_tool, and
segmented raw ffmpeg HDR) live in:
  ~/.config/mpv/archive/deprecated/hdr_analyse_backup.py

Output:
  ~/.config/mpv/cache/scripts/hdr_analysis/<md5>.curve.json
"""

import argparse
import hashlib
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

sys.pycache_prefix = str(Path.home() / ".config" / "mpv" / "cache" / "__pycache__")

# ── Paths / tools ─────────────────────────────────────────────────────────────

CACHE_DIR  = Path.home() / ".config" / "mpv" / "cache" / "scripts" / "hdr_analysis"
VS_BUNDLE  = Path.home() / ".config" / "mpv" / "VapourSynth"
VS_PYTHON  = VS_BUNDLE / "venv/bin/python"
VS_PLACEBO = VS_BUNDLE / "plugins/libvs_placebo.dylib"
VS_LIB_DIR = VS_BUNDLE / "lib"
VS_VK_ICD  = VS_BUNDLE / "scripts/MoltenVK_icd.json"

DOVI_TOOL  = shutil.which("dovi_tool") or "/opt/homebrew/bin/dovi_tool"
FFMPEG     = shutil.which("ffmpeg")    or "/opt/homebrew/bin/ffmpeg"
FFPROBE    = shutil.which("ffprobe")   or "/opt/homebrew/bin/ffprobe"

ANALYSIS_WIDTH  = 1920
HWDEC_BLACKLIST = {"av1"}
SW_DECODER_OVERRIDE = {"av1": "libdav1d"}
SIG_BLACK, SIG_WHITE = 64.0, 940.0

# Single-pass SDR max(R,G,B) graph streaming YAVG/YMAX to stdout.
SDR_GRAPH = (
    "[0:v:0]scale='min(iw,{width})':-1:flags=neighbor,setparams=colorspace=bt709,"
    "format=gbrp10le,extractplanes=r+g+b[r][g][b];"
    "[r][g]blend=all_mode=lighten[rg];"
    "[rg][b]blend=all_mode=lighten,format=yuv420p10le,"
    "signalstats,metadata=print:file=-[o]"
)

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


def _default_target_peak() -> float:
    conf = Path.home() / ".config/mpv/script-opts/auto_brightness.conf"
    if conf.exists():
        try:
            vals = {}
            for line in conf.read_text(encoding="utf-8", errors="replace").splitlines():
                line = line.split("#", 1)[0].strip()
                if "=" in line:
                    k, v = line.split("=", 1)
                    vals[k.strip()] = v.strip()
            for key in ("display_peak_nits", "hdr_brightness"):
                if key in vals:
                    val = float(vals[key].lower().rstrip("nits").strip())
                    if val > 0:
                        return val
        except (OSError, ValueError):
            pass
    return 500.0


DEFAULT_TARGET_PEAK = _default_target_peak()


# ── Helpers ───────────────────────────────────────────────────────────────────

def file_md5(path: str) -> str:
    return hashlib.md5(str(Path(path).resolve()).encode()).hexdigest()


def cache_path_curve(video: str) -> Path:
    return CACHE_DIR / f"{file_md5(video)}.curve.json"


def cache_path_failed(video: str) -> Path:
    return CACHE_DIR / f"{file_md5(video)}.failed"


def _progress_path(video: str) -> Path:
    return CACHE_DIR / f"{file_md5(video)}.progress.json"


def _live_path(video: str) -> Path:
    return CACHE_DIR / f"{file_md5(video)}.live.jsonl"


def _buffer_path(video: str) -> Path:
    return CACHE_DIR / f"{file_md5(video)}.buffer.jsonl"


def _buffer_pos_path(video: str) -> Path:
    return CACHE_DIR / f"{file_md5(video)}.buffer.pos"


class _LiveStream:
    """Buffers NDJSON samples and flushes periodically for live CABC tailing."""
    def __init__(self, path: Path, throttle_pos_path: Path = None, buffer_ahead: float = 0.0):
        self.path = path
        self._pos_path = throttle_pos_path
        self._buffer_ahead = buffer_ahead
        self._buf = []
        self._fp = None
        self._last_pos_check = 0.0
        self._play_pos = 0.0
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            self._fp = open(self.path, "w", encoding="utf-8")
        except OSError:
            self._fp = None

    def append(self, s: dict) -> None:
        if self._fp is None:
            return
        cut = ',"cut":true' if s.get("cut") else ""
        self._buf.append(f'{{"t":{s["t"]},"p":{_sig4(s["p"])},"a":{_sig4(s["a"])}{cut}}}\n')

    def flush(self) -> None:
        if self._fp is None or not self._buf:
            return
        try:
            self._fp.writelines(self._buf)
            self._fp.flush()
            self._buf.clear()
        except OSError:
            pass

    def throttle(self, sample_t: float) -> None:
        if not self._pos_path or self._buffer_ahead <= 0:
            return
        while True:
            now = time.time()
            if now - self._last_pos_check >= 0.25:
                self._last_pos_check = now
                try:
                    st = self._pos_path.stat()
                    if now - st.st_mtime > 15.0:
                        return  # mpv closed or stale
                    self._play_pos = float(self._pos_path.read_text(encoding="utf-8").strip())
                except (OSError, ValueError):
                    pass
            if (sample_t - self._play_pos) <= self._buffer_ahead:
                return
            self.flush()
            time.sleep(0.25)

    def close(self) -> None:
        self.flush()
        if self._fp is not None:
            try:
                self._fp.close()
            except OSError:
                pass
            self._fp = None


def _log_path(video: str) -> Path:
    return CACHE_DIR / f"{file_md5(video)}.log"


def _lock_path(video: str) -> Path:
    return CACHE_DIR / f"{file_md5(video)}.lock"


def _unlink(p: Path) -> None:
    try:
        p.unlink(missing_ok=True)
    except OSError:
        pass


def _write_status(video: str, **fields) -> None:
    fields["time"] = time.time()
    p = _progress_path(video)
    tmp = p.with_suffix(".tmp")
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(fields, f)
        tmp.replace(p)
    except OSError:
        _unlink(tmp)


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def _running_pid(video: str):
    try:
        other = int(_lock_path(video).read_text().strip())
    except (OSError, ValueError):
        return None
    return other if other != os.getpid() and _pid_alive(other) else None


def _notify(title: str, msg: str) -> None:
    try:
        subprocess.run(
            ["osascript", "-e", "on run argv\ndisplay notification (item 2 of argv) with title (item 1 of argv)\nend run",
             title, msg],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5,
        )
    except Exception:
        pass


def _decoder_args(codec: str) -> list:
    c = codec.lower()
    if c in HWDEC_BLACKLIST:
        dec = SW_DECODER_OVERRIDE.get(c)
        args = ["-hwaccel", "none"]
        if dec:
            args += ["-c:v", dec]
            if dec == "libdav1d":
                args += ["-export_side_data", "film_grain"]
        return args
    return ["-hwaccel", "videotoolbox"]


def pq_to_nits(pq: float) -> float:
    if pq <= 0:
        return 0.0
    m1, m2 = 0.1593017578125, 78.84375
    c1, c2, c3 = 0.8359375, 18.8515625, 18.6875
    p = pq ** (1.0 / m2)
    den = c2 - c3 * p
    return 10000.0 * (max(p - c1, 0.0) / den) ** (1.0 / m1) if den > 0 else 10000.0


def sdr_to_nits(sig: float, peak: float = 100.0) -> float:
    return peak * (sig ** 2.2) if sig > 0 else 0.0


def _sig4(x: float) -> float:
    return float(f"{x:.4g}") if x >= 0.01 else 0.0


def probe_video(video: str) -> dict:
    info = {
        "fps": 24.0, "duration": None, "codec": "", "transfer": "",
        "width": 1920, "height": 1080,
        "is_dovi": False, "dovi_profile": None,
        "max_cll": None, "max_fall": None, "master_max": None,
    }
    try:
        res = subprocess.run(
            [FFPROBE, "-v", "quiet", "-print_format", "json", "-show_format",
             "-show_streams", "-select_streams", "v:0", video],
            capture_output=True, text=True, timeout=15,
        )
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

    info["width"] = int(stream.get("width") or 1920)
    info["height"] = int(stream.get("height") or 1080)
    info["codec"] = stream.get("codec_name", "") or ""
    info["transfer"] = stream.get("color_transfer", "") or ""

    for sd in stream.get("side_data_list", []):
        kind = sd.get("side_data_type")
        if kind == "DOVI configuration record":
            info["is_dovi"] = True
            info["dovi_profile"] = sd.get("dv_profile")
        elif kind == "Content light level metadata":
            info["max_cll"] = sd.get("max_content")
            info["max_fall"] = sd.get("max_average")
        elif kind == "Mastering display metadata":
            ml = sd.get("max_luminance")
            if ml is not None:
                try:
                    a, _, b = str(ml).partition("/")
                    info["master_max"] = float(a) / (float(b) if b else 1.0)
                except (ValueError, ZeroDivisionError):
                    pass
    return info


def _derive_scene_cuts(series: list, avg_thresh: float = 0.20,
                       peak_thresh: float = 0.50, min_gap_sec: float = 0.4) -> int:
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


def commit(series: list, source: str, video: str, info: dict, t_start: float) -> bool:
    if not series:
        print("[!] Backend produced no data.")
        return False

    peaks = sorted(s["p"] for s in series)
    n = len(peaks)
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
    hdr.update({
        "source": source,
        "total_points": n,
        "max_peak_nits": round(peaks[-1], 1),
        "mean_peak_nits": round(sum(peaks) / n, 1),
        "p95_peak_nits": round(peaks[round(0.95 * (n - 1))], 1),
        "peak_avg_nits": round(max(s["a"] for s in series), 1),
    })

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
        _unlink(_live_path(video))
    except Exception:
        _unlink(tmp)
        raise

    print(f"[Peak] max={hdr['max_peak_nits']:.1f}n mean={hdr['mean_peak_nits']:.1f}n "
          f"p95={hdr['p95_peak_nits']:.1f}n")
    print(f"[OK] {source}: {n:,} frames in {time.time() - t_start:.1f}s -> {out}")
    return True


def _scaled_dims(info: dict) -> tuple:
    sw, sh = info["width"], info["height"]
    if sw > ANALYSIS_WIDTH:
        return ANALYSIS_WIDTH, max(2, (int(round(sh * ANALYSIS_WIDTH / sw)) // 2) * 2)
    return (sw // 2) * 2, (sh // 2) * 2


def _report_progress(video: str, pid: int, t0: float, media: float, dur: float) -> None:
    elapsed = time.time() - t0
    rate = media / elapsed if elapsed > 0.5 else 0.0
    fields = {"state": "running", "pid": pid, "elapsed_s": round(elapsed)}
    if dur > 0:
        fields["pct"] = round(min(99.9, 100.0 * media / dur), 1)
        if rate > 0.05:
            fields["speed"] = round(rate, 2)
            fields["eta_s"] = round(max(0.0, (dur - media) / rate))
    _write_status(video, **fields)


# ── Pipeline 1: vs_placebo (HDR) ──────────────────────────────────────────────

def _extract_dovi_rpu(video: str, codec: str) -> tuple:
    if not os.path.exists(DOVI_TOOL):
        return None, set()
    with tempfile.TemporaryDirectory(prefix="hdr_dovi_") as td:
        rpu_path = os.path.join(td, "rpu.bin")
        scenes_path = os.path.join(td, "scenes.txt")
        ff_rpu = [FFMPEG, "-nostdin", "-loglevel", "error", "-i", video, "-c:v", "copy"]
        if codec == "hevc":
            ff_rpu += ["-bsf:v", "hevc_mp4toannexb"]
        ff_rpu += ["-f", codec or "hevc", "-"]
        p_ff = subprocess.Popen(ff_rpu, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        p_dv = subprocess.Popen([DOVI_TOOL, "extract-rpu", "-", "-o", rpu_path],
                                stdin=p_ff.stdout, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        p_ff.stdout.close()
        _, dv_err = p_dv.communicate(timeout=300)
        p_ff.wait(timeout=30)
        if p_dv.returncode != 0 or not os.path.exists(rpu_path) or os.path.getsize(rpu_path) == 0:
            print(f"[!] RPU extraction failed ({dv_err.decode('utf-8', 'replace').strip()}); falling back to base HDR layer.")
            return None, set()
        with open(rpu_path, "rb") as rf:
            nalus = [x for x in rf.read().split(b"\x00\x00\x00\x01") if x]
        print(f"[*] Loaded {len(nalus):,} Dolby Vision RPU frames for vs_placebo.")
        dv_cuts = set()
        r_sc = subprocess.run([DOVI_TOOL, "export", "-i", rpu_path, "-d", f"scenes={scenes_path}"],
                              capture_output=True, text=True, timeout=120)
        if r_sc.returncode == 0 and os.path.exists(scenes_path):
            with open(scenes_path, "r") as sf:
                dv_cuts = {int(ln) for ln in sf if ln.strip().isdigit()}
        return nalus, dv_cuts


def run_placebo_hdr(video: str, info: dict, target_peak: float, no_scdet: bool,
                    start_t: float = 0.0, live_stream: bool = False, buffer_ahead: float = 20.0) -> bool:
    """Runs inside VapourSynth's venv with DYLD_LIBRARY_PATH / VK_ICD_FILENAMES."""
    import vapoursynth as vs
    import numpy as np

    if not VS_PLACEBO.exists():
        print(f"[!] Missing {VS_PLACEBO}")
        return False

    t0 = time.time()
    fps = info["fps"] or 24.0
    w, h = _scaled_dims(info)
    core = vs.core
    core.std.LoadPlugin(str(VS_PLACEBO))

    rpu_nalus, dv_cuts = _extract_dovi_rpu(video, info["codec"]) if (info["is_dovi"] and not live_stream) else (None, set())
    use_dovi = 1 if rpu_nalus else 0
    src_csp = 3 if use_dovi else (2 if info["transfer"] == "arib-std-b67" else 1)
    src_max = float(info.get("max_cll") or info.get("master_max") or 1000.0)
    dst_max = float(target_peak)
    dst_min = max(0.005, dst_max / 1000.0)

    seek_args = ["-ss", f"{start_t:.3f}"] if start_t > 0.1 else []
    cmd = [FFMPEG, "-nostdin", "-loglevel", "error"] + _decoder_args(info["codec"]) + seek_args + [
        "-i", video, "-vf", f"scale={w}:{h}:flags=neighbor,format=yuv420p16le",
        "-an", "-sn", "-dn", "-f", "rawvideo", "-pix_fmt", "yuv420p16le", "-",
    ]
    y_sz = w * h * 2
    uv_sz = (w // 2) * (h // 2) * 2
    frame_sz = y_sz + 2 * uv_sz

    proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, bufsize=frame_sz * 4)
    with _ACTIVE_LOCK:
        _ACTIVE.add(proc)

    err_tail = bytearray()
    def _drain_err():
        try:
            while chunk := proc.stderr.read(4096):
                err_tail.extend(chunk)
                if len(err_tail) > 4096:
                    del err_tail[:-4096]
        except Exception:
            pass
    threading.Thread(target=_drain_err, daemon=True).start()

    bufs = {}
    cond = threading.Condition()
    eof = [False]
    max_read = [0]
    last_consumed = [-1]

    def _reader():
        r_idx = 0
        try:
            while True:
                raw = proc.stdout.read(frame_sz)
                if not raw or len(raw) < frame_sz:
                    break
                with cond:
                    while (r_idx - last_consumed[0]) > 32:
                        cond.wait(0.01)
                    bufs[r_idx] = raw
                    r_idx += 1
                    max_read[0] = r_idx
                    for k in [k for k in bufs if k < r_idx - 48]:
                        del bufs[k]
                    cond.notify_all()
        finally:
            with cond:
                eof[0] = True
                cond.notify_all()
    threading.Thread(target=_reader, daemon=True).start()

    blank = core.std.BlankClip(format=vs.YUV420P16, width=w, height=h, length=10_000_000)

    def feed(n, f):
        with cond:
            while n >= max_read[0] and not eof[0]:
                cond.wait(0.05)
            raw = bufs.get(n)
            if n > last_consumed[0]:
                last_consumed[0] = n
            cond.notify_all()
        fout = f.copy()
        if raw is None:
            if n >= max_read[0] or eof[0]:
                fout.props["_EOF"] = 1
            if rpu_nalus is not None:
                fout.props["DolbyVisionRPU"] = rpu_nalus[-1]
            return fout
        mv = memoryview(raw)
        np.copyto(np.asarray(fout[0]), np.frombuffer(mv[0:y_sz], dtype=np.uint16).reshape(h, w))
        np.copyto(np.asarray(fout[1]), np.frombuffer(mv[y_sz:y_sz + uv_sz], dtype=np.uint16).reshape(h // 2, w // 2))
        np.copyto(np.asarray(fout[2]), np.frombuffer(mv[y_sz + uv_sz:frame_sz], dtype=np.uint16).reshape(h // 2, w // 2))
        if rpu_nalus is not None:
            fout.props["DolbyVisionRPU"] = rpu_nalus[n] if n < len(rpu_nalus) else rpu_nalus[-1]
        return fout

    clip = core.std.ModifyFrame(blank, blank, feed)
    tm = core.placebo.Tonemap(
        clip, src_csp=src_csp, dst_csp=1, dst_prim=12,
        src_max=src_max, src_min=0.005, dst_max=dst_max, dst_min=dst_min,
        dynamic_peak_detection=0, gamut_mapping=1,
        tone_mapping_function_s="spline", contrast_recovery=0.3, use_dovi=use_dovi,
    )
    rgb = core.resize.Point(tm, format=vs.RGB48, matrix_in_s="2020ncl", range_in_s="limited")
    r = core.std.ShufflePlanes(rgb, 0, vs.GRAY)
    g = core.std.ShufflePlanes(rgb, 1, vs.GRAY)
    b = core.std.ShufflePlanes(rgb, 2, vs.GRAY)
    expr_fn = core.akarin.Expr if hasattr(core, "akarin") else core.std.Expr
    stats = core.std.PlaneStats(expr_fn([r, g, b], "x y max z max"))

    series = []
    idx = 0
    dur = info.get("duration") or 0.0
    last_log_t = t0
    last_live_t = t0
    live = _LiveStream(
        _buffer_path(video) if live_stream else _live_path(video),
        throttle_pos_path=_buffer_pos_path(video) if live_stream else None,
        buffer_ahead=buffer_ahead if live_stream else 0.0,
    )
    gen = stats.frames(prefetch=4 if live_stream else 8)
    try:
        for fr in gen:
            pr = fr.props
            if pr.get("_EOF"):
                break
            sample_t = round(start_t + idx / fps, 3)
            sample = {
                "t": sample_t,
                "p": pq_to_nits(pr["PlaneStatsMax"] / 65535.0),
                "a": pq_to_nits(pr["PlaneStatsAverage"]),
                "cut": (idx == 0 or idx in dv_cuts) if dv_cuts else False,
            }
            if not live_stream:
                series.append(sample)
            live.append(sample)
            idx += 1
            now = time.time()
            if live_stream:
                if idx % 12 == 0 or (now - last_live_t) >= 0.25:
                    last_live_t = now
                    live.flush()
                    live.throttle(sample_t)
            else:
                if idx % 60 == 0 and (now - last_live_t) >= 1.0:
                    last_live_t = now
                    live.flush()
                if idx % 120 == 0 and (now - last_log_t) >= 2.0:
                    last_log_t = now
                    media = idx / fps
                    elapsed = now - t0
                    rate = media / elapsed if elapsed > 0.5 else 0.0
                    pct_str = f"{min(99.9, 100.0 * media / dur):.1f}%" if dur > 0 else f"{idx:,}f"
                    eta_s = max(0.0, (dur - media) / rate) if (dur > 0 and rate > 0.05) else None
                    eta_str = f", ETA {int(eta_s // 60)}m{int(eta_s % 60):02d}s" if eta_s is not None else ""
                    print(f"[*] vs_placebo {idx:,} frames ({pct_str}, {idx / elapsed:.1f} fps{eta_str})", flush=True)
                    _report_progress(video, os.getpid(), t0, media, dur)
        proc.wait()
    finally:
        live.close()
        gen.close()
        del gen, stats, r, g, b, rgb, tm, clip, blank
        with _ACTIVE_LOCK:
            _ACTIVE.discard(proc)
        if proc.poll() is None:
            proc.kill()
            proc.wait()

    if live_stream:
        return idx > 0

    if proc.returncode != 0 and not series:
        print(f"[!] ffmpeg failed in placebo: {bytes(err_tail).decode('utf-8', 'replace').strip()[-300:]}")
        return False
    if not series:
        print("[!] vs_placebo produced 0 frames.")
        return False

    if not no_scdet:
        if dv_cuts:
            print(f"[*] Using {sum(1 for s in series if s['cut']):,} native Dolby Vision scene cuts.")
        else:
            print(f"[*] Derived {_derive_scene_cuts(series):,} scene cuts from vs_placebo series.")
    else:
        for s in series:
            s["cut"] = False
        series[0]["cut"] = True

    tag = "vs_placebo DV+spline" if use_dovi else "vs_placebo spline"
    return commit(series, f"{tag} ({int(dst_max)}n)", video, info, t0)


# ── Pipeline 2: ffmpeg (SDR) ──────────────────────────────────────────────────

def run_ffmpeg_sdr(video: str, info: dict, no_scdet: bool,
                   start_t: float = 0.0, live_stream: bool = False, buffer_ahead: float = 20.0) -> bool:
    t0 = time.time()
    dur = info.get("duration") or 0.0
    span = SIG_WHITE - SIG_BLACK
    seek_args = ["-ss", f"{start_t:.3f}"] if start_t > 0.1 else []
    cmd = [FFMPEG, "-nostdin", "-loglevel", "error", "-reinit_filter", "0"] + _decoder_args(info["codec"]) + seek_args + [
        "-i", video, "-filter_complex", SDR_GRAPH.format(width=ANALYSIS_WIDTH),
        "-map", "[o]", "-an", "-sn", "-dn", "-f", "null", "-",
    ]
    print("[*] Running ffmpeg SDR max(RGB) pass (bt709 / gamma 2.2)...")
    proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True, bufsize=1)
    with _ACTIVE_LOCK:
        _ACTIVE.add(proc)

    err_tail = []
    def _drain_err():
        try:
            for ln in proc.stderr:
                err_tail.append(ln)
                if len(err_tail) > 20:
                    err_tail.pop(0)
        except Exception:
            pass
    threading.Thread(target=_drain_err, daemon=True).start()

    series = []
    t = yavg = ymax = None
    last_log_t = t0
    last_live_t = t0
    live = _LiveStream(
        _buffer_path(video) if live_stream else _live_path(video),
        throttle_pos_path=_buffer_pos_path(video) if live_stream else None,
        buffer_ahead=buffer_ahead if live_stream else 0.0,
    )
    count = 0
    try:
        for line in proc.stdout:
            if line.startswith("frame:"):
                t = start_t + float(line.rsplit("pts_time:", 1)[1])
                yavg = ymax = None
            elif line.startswith("lavfi.signalstats.YAVG="):
                yavg = float(line.split("=", 1)[1])
            elif line.startswith("lavfi.signalstats.YMAX="):
                ymax = float(line.split("=", 1)[1])
            else:
                continue
            if yavg is not None and ymax is not None and t is not None:
                sample = {
                    "t": round(t, 3),
                    "p": sdr_to_nits((ymax - SIG_BLACK) / span),
                    "a": sdr_to_nits((yavg - SIG_BLACK) / span),
                    "cut": count == 0,
                }
                if not live_stream:
                    series.append(sample)
                live.append(sample)
                count += 1
                yavg = ymax = None
                now = time.time()
                if live_stream:
                    if count % 12 == 0 or (now - last_live_t) >= 0.25:
                        last_live_t = now
                        live.flush()
                        live.throttle(sample["t"])
                else:
                    if count % 120 == 0 and (now - last_live_t) >= 1.0:
                        last_live_t = now
                        live.flush()
                    if count % 240 == 0 and (now - last_log_t) >= 2.0:
                        last_log_t = now
                        _report_progress(video, os.getpid(), t0, t, dur)
        proc.wait()
    finally:
        live.close()
        with _ACTIVE_LOCK:
            _ACTIVE.discard(proc)
        if proc.poll() is None:
            proc.kill()
            proc.wait()

    if live_stream:
        return count > 0

    if proc.returncode != 0 and not series:
        print(f"[!] ffmpeg SDR failed: {''.join(err_tail).strip()[-300:]}")
        return False
    if not series:
        print("[!] ffmpeg SDR produced 0 frames.")
        return False

    if not no_scdet:
        print(f"[*] Derived {_derive_scene_cuts(series):,} scene cuts from SDR series.")
    else:
        series[0]["cut"] = True

    return commit(series, "ffmpeg SDR max(RGB)", video, info, t0)


# ── Detach & Entry ────────────────────────────────────────────────────────────

def _needs_vs_reexec(method: str, is_hdr: bool) -> bool:
    use_placebo = method == "placebo" or (method == "auto" and is_hdr)
    if not use_placebo:
        return False
    return Path(sys.executable).resolve() != VS_PYTHON.resolve() and VS_PYTHON.exists()


def main():
    ap = argparse.ArgumentParser(description="Brightness analyser for mpv / cabc.lua (vs_placebo HDR + ffmpeg SDR)")
    ap.add_argument("video", help="Path to video file")
    ap.add_argument("--force", action="store_true", help="Re-analyse even if cache exists")
    ap.add_argument("--fresh", action="store_true", help=argparse.SUPPRESS)
    ap.add_argument("--no-scdet", action="store_true", help="Don't derive scene cuts (only frame 0)")
    ap.add_argument("--method", choices=["auto", "placebo", "ffmpeg"], default="auto",
                    help="auto (placebo for HDR, ffmpeg for SDR) or force placebo / ffmpeg")
    ap.add_argument("--target-peak", type=float, default=DEFAULT_TARGET_PEAK,
                    help=f"Target peak nits for placebo (default {DEFAULT_TARGET_PEAK:.0f})")
    ap.add_argument("--detach", action="store_true",
                    help="Start the scan in a detached background process and exit immediately")
    ap.add_argument("--live-stream", action="store_true",
                    help="Run throttled live-buffer mode (writes .buffer.jsonl, no .curve.json)")
    ap.add_argument("--start", type=float, default=0.0,
                    help="Start timestamp in seconds for --live-stream")
    ap.add_argument("--buffer-ahead", type=float, default=20.0,
                    help="Max seconds to stay ahead of playback in --live-stream")
    ap.add_argument("--sdr", action="store_true", help=argparse.SUPPRESS)
    ap.add_argument("--notify", action="store_true", help=argparse.SUPPRESS)
    args = ap.parse_args()

    video = str(Path(args.video).resolve())
    if not Path(video).exists():
        print(f"[!] File not found: {video}")
        sys.exit(1)

    global CACHE_DIR
    use_sdr = args.sdr or args.method == "ffmpeg"
    if not use_sdr and args.method == "auto" and args.detach:
        probe = probe_video(video)
        use_sdr = not (probe["is_dovi"] or probe["transfer"] in ("smpte2084", "arib-std-b67"))
    if use_sdr:
        CACHE_DIR = CACHE_DIR / "sdr"

    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    if args.detach:
        other = _running_pid(video)
        if other:
            print(f"[*] A scan of this file is already running (pid {other}).")
            sys.exit(0)
        _write_status(video, state="starting", pid=os.getpid())
        cmd = [sys.executable, "-B", os.path.abspath(__file__), video, "--notify",
               "--method", args.method, "--target-peak", str(args.target_peak)]
        if use_sdr:
            cmd.append("--sdr")
        if args.no_scdet:
            cmd.append("--no-scdet")
        if args.force or args.fresh:
            cmd.append("--force")
        log = open(_log_path(video), "w", encoding="utf-8")
        p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                             start_new_session=True, close_fds=True)
        print(f"[*] Scan started in the background (pid {p.pid}). Log: {_log_path(video)}")
        sys.exit(0)

    info = probe_video(video)
    is_hdr = info["is_dovi"] or info["transfer"] in ("smpte2084", "arib-std-b67")
    use_placebo = args.method == "placebo" or (args.method == "auto" and is_hdr)
    if not use_placebo and not use_sdr:
        CACHE_DIR = CACHE_DIR / "sdr"
        CACHE_DIR.mkdir(parents=True, exist_ok=True)

    if _needs_vs_reexec(args.method, is_hdr):
        env = os.environ.copy()
        env["DYLD_LIBRARY_PATH"] = str(VS_LIB_DIR)
        env["VK_ICD_FILENAMES"] = str(VS_VK_ICD)
        os.execve(str(VS_PYTHON), [str(VS_PYTHON), "-B", os.path.abspath(__file__)] + sys.argv[1:], env)

    if args.live_stream:
        use_placebo = args.method == "placebo" or (args.method == "auto" and is_hdr)
        ok = (run_placebo_hdr(video, info, args.target_peak, True, args.start, True, args.buffer_ahead)
              if use_placebo else
              run_ffmpeg_sdr(video, info, True, args.start, True, args.buffer_ahead))
        sys.exit(0 if ok else 1)

    other = _running_pid(video)
    if other:
        print(f"[!] Another analysis of this file is already running (pid {other}).")
        sys.exit(1)

    lock = _lock_path(video)
    lock.write_text(str(os.getpid()))

    def _term(*_):
        _kill_active()
        _unlink(lock)
        os._exit(143)
    signal.signal(signal.SIGTERM, _term)

    out_curve, failed = cache_path_curve(video), cache_path_failed(video)
    ok = False
    err_msg = None
    try:
        if args.force or args.fresh:
            _unlink(failed)
        elif out_curve.exists():
            try:
                cached = json.loads(out_curve.read_text(encoding="utf-8"))
                if cached.get("series") and cached.get("src_size") == Path(video).stat().st_size:
                    print(f"[OK] Already analysed: {out_curve}")
                    _write_status(video, state="done", pct=100.0, pid=os.getpid())
                    sys.exit(0)
            except (OSError, ValueError):
                pass

        print(f"[*] FPS={info['fps']:.3f} Duration={info['duration']} Codec={info['codec']} "
              f"Transfer={info['transfer'] or '?'} DOVI={info['is_dovi']}")

        if use_placebo:
            print(f"[*] Running vs_placebo spline tone-map pass (target_peak={args.target_peak:.0f} nits)...")
            ok = run_placebo_hdr(video, info, args.target_peak, args.no_scdet)
        else:
            ok = run_ffmpeg_sdr(video, info, args.no_scdet)

        if ok:
            _unlink(failed)
            _write_status(video, state="done", pct=100.0, pid=os.getpid())
        else:
            err_msg = "Scan failed"
            failed.write_text(json.dumps({"time": time.time(), "path": video, "error": err_msg}))
            _write_status(video, state="failed", pid=os.getpid(), error=err_msg)
    finally:
        _unlink(lock)
        if args.notify:
            name = Path(video).name
            _notify("HDR scan finished" if ok else "HDR scan stopped",
                    name if ok else f"{name}: {err_msg or 'error'}")

    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
