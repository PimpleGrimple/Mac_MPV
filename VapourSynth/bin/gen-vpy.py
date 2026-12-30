#!/usr/bin/env python3
"""Generate the VapourSynth scripts used by vsprocess."""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path


def build_pass1(args: argparse.Namespace) -> None:
    field_order = args.field_order
    tfm_cthresh = args.tfm_cthresh
    tfm_mi = args.tfm_mi
    start_sec = args.start
    end_sec = args.end

    lines = [
        "import os, sys",
        "BUNDLE = os.path.expanduser('~/.config/mpv/VapourSynth')",
        "sys.path.insert(0, os.path.join(BUNDLE, 'scripts'))",
        "import vapoursynth as vs",
        "import vsload",
        "core = vs.core",
        "vsload.load(core)",
        "",
        f"src = {args.input!r}",
        "try:",
        "    clip = core.bs.VideoSource(src, cachepath=os.path.expanduser('~/.cache/bsindex'))",
        "except Exception:",
        "    clip = core.ffms2.Source(src)",
        "",
        "fps = clip.fps.numerator / clip.fps.denominator if clip.fps.numerator > 0 else 24000/1001",
        f"sf = int({start_sec} * fps) if {start_sec} > 0 else 0",
        f"ef = int({end_sec} * fps) if {end_sec} > 0 else clip.num_frames",
        "if sf > 0 or ef < clip.num_frames:",
        "    clip = clip[sf:ef]",
        "",
        "try:",
        f"    clip = core.tivtc.TFM(clip, order={field_order}, mode=1, cthresh={tfm_cthresh}, MI={tfm_mi}, output={args.matches!r})",
        f"    clip = core.tivtc.TDecimate(clip, mode=4, hybrid=2, vfrDec=1, output={args.metrics!r})",
        "except AttributeError:",
        '    raise RuntimeError("\\n[!] FATAL: You are missing the \'tivtc\' plugin.\\n"',
        '                       "\'vivtc\' cannot generate VFR timecodes. You must install dubhater\'s TIVTC port.")',
        "",
        "clip.set_output()",
    ]

    Path(args.output).write_text("\n".join(lines) + "\n", encoding="utf-8")


def build_main(args: argparse.Namespace) -> None:
    mode = str(args.mode)
    fo, fw, fh, dw, dh = args.field_order, args.final_width, args.final_height, args.display_width, args.crop_height
    no_model, no_cs, no_cnr = args.no_model, args.no_chroma_shift, args.no_cnr
    bwdif_repair, no_denoise, deband = args.bwdif_repair, args.no_denoise, args.deband
    crop_l, crop_r, crop_t, crop_b = args.crop_left, args.crop_right, args.crop_top, args.crop_bottom
    tfm_cthresh, tfm_mi = args.tfm_cthresh, args.tfm_mi
    start_sec, end_sec = args.start, args.end
    nnsize, nneurons, ediqual = args.nnsize, args.nneurons, args.ediqual
    model_name = args.model.lower()
    denoise_method = args.denoise_method.lower()

    if denoise_method not in ("vbm3d", "bm3d", "bm3d_fast", "dfttest", "none"):
        raise SystemExit(f"Unknown denoise method: {denoise_method}")

    if min(
        args.denoise_radius,
        args.dfttest_tbsize,
        args.deblock_quant,
        args.chroma_radius,
        args.chroma_threshold,
        args.deband_range,
        args.deband_edge_thr,
        args.deband_detail_thr,
        args.deband_feather,
        args.upscale_skip_above,
        args.pre_downscale_height,
        args.output_max_height,
    ) < 0:
        raise SystemExit("Preset numeric options cannot be negative")

    if model_name == "realesrgan":
        model_name = "ani4k"

    try:
        total_mem = os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES")
        total_gb = total_mem / (1024**3)
    except (AttributeError, OSError, ValueError):
        total_gb = 8.0

    if total_gb <= 8.5:
        cache_mb = 5632
    elif total_gb <= 16.5:
        cache_mb = 11264
    else:
        cache_mb = int((total_gb - 4) * 1024)
    cache_mb = max(4096, cache_mb)

    qtgmc_nnedi3fix = args.qtgmc_args == "TR0=0, TR1=0, TR2=0"

    lines = [
        "import sys, os, functools",
        "orig_stdout_fd = os.dup(1)",
        "os.dup2(2, 1)",
        "print = functools.partial(print, file=sys.stderr, flush=True)",
        "",
        "BUNDLE = os.path.expanduser('~/.config/mpv/VapourSynth')",
        "sys.path.insert(0, os.path.join(BUNDLE, 'scripts'))",
        "import vapoursynth as vs",
        "import vsload",
        "core = vs.core",
        "vsload.load(core)",
        f"core.max_cache_size = {cache_mb}",
        "p_deinterlace = vsload.preset('deinterlace')",
        "p_chroma = vsload.preset('chroma')",
        "p_denoise = vsload.preset('denoise')",
        "p_deband = vsload.preset('deband')",
        "p_upscale = vsload.preset('upscale')",
        "",
        f"SRC = {args.input!r}",
        "try:",
        "    clip = core.bs.VideoSource(SRC, cachepath=os.path.expanduser('~/.cache/bsindex'))",
        "except Exception:",
        "    clip = core.ffms2.Source(SRC)",
        "print(f'[1] Source: {clip.width}x{clip.height} @ {clip.fps}  {clip.num_frames} frames')",
        "",
        "fps = clip.fps.numerator / clip.fps.denominator if clip.fps.numerator > 0 else 24000/1001",
        f"sf = int({start_sec} * fps) if {start_sec} > 0 else 0",
        f"ef = int({end_sec} * fps) if {end_sec} > 0 else clip.num_frames",
        "if sf > 0 or ef < clip.num_frames:",
        "    clip = clip[sf:ef]",
        "    print(f'[2] Trimming: frames {sf} to {ef}')",
        "",
    ]

    if mode == "3":
        lines += [
            "try:",
            f"    matched = core.tivtc.TFM(clip, order={fo}, mode=1, cthresh={tfm_cthresh}, MI={tfm_mi}, input={args.matches!r})",
            "except AttributeError:",
            '    raise RuntimeError("Missing the \'tivtc\' plugin; install dubhater\'s TIVTC port.")',
            "try:",
            f"    vfr_clip = core.tivtc.TDecimate(matched, mode=5, hybrid=2, vfrDec=1, input={args.metrics!r}, tfmIn={args.matches!r}, mkvOut={args.timecodes!r})",
            "except AttributeError:",
            '    raise RuntimeError("Missing the \'tivtc\' plugin; install dubhater\'s TIVTC port.")',
            "_n = vfr_clip.num_frames",
            "print(f'  VFR scan: {_n} output frames...', file=sys.stderr, flush=True)",
            "_combed = []",
            "for _i in range(_n):",
            "    if _i > 0 and _i % 5000 == 0:",
            "        print(f'  Scan {_i}/{_n} ({_i*100//_n}%)', file=sys.stderr, flush=True)",
            "    _combed.append(1 if vfr_clip.get_frame(_i).props.get('_Combed', 0) > 0 else 0)",
            "print(f'  Combed: {sum(_combed)}/{_n}', file=sys.stderr, flush=True)",
            "_prog_dur_ms = 1001 / 24.0",
            "_comb_dur_ms = 1001 / 60.0",
            "_out_times_ms = []",
            "_cur_ms = 0.0",
            "for _is_combed in _combed:",
            "    if _is_combed:",
            "        _out_times_ms.extend((_cur_ms, _cur_ms + _comb_dur_ms))",
            "        _cur_ms += _comb_dur_ms * 2",
            "    else:",
            "        _out_times_ms.append(_cur_ms)",
            "        _cur_ms += _prog_dur_ms",
            f"with open({args.timecodes!r}, 'w') as _tf:",
            "    _tf.write('# timecode format v2\\n')",
            "    _tf.writelines(f'{t:.6f}\\n' for t in _out_times_ms)",
            "print(f'  Timecodes v2: {len(_out_times_ms)} entries, {_cur_ms/1000:.3f}s total', file=sys.stderr, flush=True)",
            f"vfr_bob = p_deinterlace.qtgmc_bob(vfr_clip, field_order={fo}, nnsize={nnsize}, nneurons={nneurons}, ediqual={ediqual}, nnedi3fix={qtgmc_nnedi3fix!r}, fps_divisor=1)",
            "bob_even = vfr_bob[::2]",
            "bob_odd = vfr_bob[1::2]",
            "_segs = []",
            "_i = 0",
            "while _i < len(_combed):",
            "    if _combed[_i] == 0:",
            "        _j = _i",
            "        while _j < len(_combed) and _combed[_j] == 0: _j += 1",
            "        _segs.append(vfr_clip.std.Trim(first=_i, last=_j-1))",
            "        _i = _j",
            "    else:",
            "        _segs.append(bob_even.std.Trim(first=_i, last=_i))",
            "        _segs.append(bob_odd.std.Trim(first=_i, last=_i))",
            "        _i += 1",
            "clip = core.std.Splice(_segs) if len(_segs) > 1 else (_segs[0] if _segs else vfr_clip)",
            "print(f'[4] Mode 3 VFR Bob: {clip.num_frames} out / {vfr_clip.num_frames} TDecimate in', file=sys.stderr, flush=True)",
            "",
        ]
    else:
        lines += [
            f"clip = p_deinterlace.apply(clip, mode={mode!r}, field_order={fo}, bwdif={bool(bwdif_repair)!r}, nnsize={nnsize}, nneurons={nneurons}, ediqual={ediqual}, nnedi3fix={qtgmc_nnedi3fix!r})",
            f"print('[4] Deinterlace mode {mode}: ' + str(clip.fps))",
            "",
        ]

    if crop_l > 0 or crop_r > 0 or crop_t > 0 or crop_b > 0:
        lines += [
            f"clip = core.std.Crop(clip, left={crop_l}, right={crop_r}, top={crop_t}, bottom={crop_b})",
            f"print(f'[4a] Cropped to: {{clip.width}}x{{clip.height}} (L:{crop_l} R:{crop_r} T:{crop_t} B:{crop_b})')",
            "",
        ]

    if (not no_cs and mode != "0") or (not no_cnr):
        lines += [
            f"clip = p_chroma.apply(clip, shift={bool(not no_cs and mode != '0')!r}, shift_x=-0.5, shift_y=0.0, cnr={bool(not no_cnr)!r}, cnr_mode='oxx', un=15, um=25, vn=15, vm=25)",
            "print('[4c] Chroma processing complete')",
            "",
        ]

    if not no_denoise:
        lines += [
            f"clip = p_denoise.apply(clip, method={denoise_method!r}, sigma={args.denoise_sigma}, chroma_sigma={args.denoise_chroma_sigma}, radius={args.denoise_radius}, dfttest_sigma={args.dfttest_sigma}, dfttest_tbsize={args.dfttest_tbsize}, dfttest_source_bits='auto', deblock={bool(args.denoise_deblock)!r}, deblock_quant={args.deblock_quant}, chroma_cleanup={bool(args.chroma_cleanup)!r}, chroma_radius={args.chroma_radius}, chroma_threshold={args.chroma_threshold})",
            f"print('[4d] Denoise preset ({denoise_method}) complete')",
            "",
        ]

    if deband:
        lines += [
            "clip = core.resize.Bicubic(clip, format=vs.YUV420P16)",
            f"clip = p_deband.apply(clip, range={args.deband_range}, thr={args.deband_thr}, grain={args.deband_grain}, edge_thr={args.deband_edge_thr}, detail_thr={args.deband_detail_thr}, feather={args.deband_feather})",
            "print('[4e] Deband preset complete')",
            "",
        ]

    if not no_model and model_name != "none":
        if args.upscale_skip_above > 0 and dh > args.upscale_skip_above:
            target_h, target_w = dh, dw
        else:
            target_h, target_w = fh, fw
        if args.output_max_height > 0 and target_h > args.output_max_height:
            target_h = args.output_max_height - (args.output_max_height % 2)
            target_w = int(round(fw * (target_h / fh)))
            target_w -= target_w % 2
        lines += [
            f"clip = core.resize.Spline36(clip, width={dw}, height={dh}, format=vs.YUV420P16)",
            f"clip = p_upscale.apply(clip, engine={model_name!r}, artcnn_model={args.artcnn_model!r}, skip_above_height={args.upscale_skip_above}, pre_downscale_height={args.pre_downscale_height}, output_max_height={args.output_max_height})",
            f"if clip.width != {target_w} or clip.height != {target_h}:",
            f"    clip = core.resize.Spline36(clip, width={target_w}, height={target_h}, format=vs.YUV420P16)",
            f"print(f'[6] Upscale preset ({model_name}): {{clip.width}}x{{clip.height}}')",
            "",
        ]
    else:
        target_h, target_w = fh, fw
        if args.output_max_height > 0 and target_h > args.output_max_height:
            target_h = args.output_max_height - (args.output_max_height % 2)
            target_w = int(round(fw * (target_h / fh)))
            target_w -= target_w % 2
        lines += [
            f"clip = core.resize.Spline36(clip, width={target_w}, height={target_h}, format=vs.YUV420P16)",
            "print('[6] Upscaling disabled; Spline36 resize complete')",
            "",
        ]

    lines += [
        "# 10-bit archival output",
        "clip = core.resize.Bicubic(clip, format=vs.YUV420P10, dither_type='error_diffusion')",
        "print('[7] Output: YUV420P10')",
        "",
        "clip = core.std.SetFrameProp(clip, prop='_SARNum', intval=1)",
        "clip = core.std.SetFrameProp(clip, prop='_SARDen', intval=1)",
        "",
        "os.dup2(orig_stdout_fd, 1)",
        "os.close(orig_stdout_fd)",
        "clip.set_output()",
    ]

    Path(args.output).write_text("\n".join(lines) + "\n", encoding="utf-8")


def add_shared_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--input", required=True)
    parser.add_argument("--field-order", type=int, required=True)
    parser.add_argument("--start", type=float, default=0.0)
    parser.add_argument("--end", type=float, default=0.0)
    parser.add_argument("--tfm-cthresh", type=int, default=9)
    parser.add_argument("--tfm-mi", type=int, default=80)
    parser.add_argument("--matches", required=True)
    parser.add_argument("--metrics", required=True)
    parser.add_argument("--output", required=True)


def make_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Generate vsprocess VapourSynth scripts.")
    subparsers = parser.add_subparsers(dest="action", required=True)

    pass1 = subparsers.add_parser("pass1", help="Generate the VFR metrics-analysis script.")
    add_shared_args(pass1)
    pass1.set_defaults(func=build_pass1)

    main = subparsers.add_parser("main", help="Generate the final processing script.")
    main.add_argument("--mode", required=True)
    main.add_argument("--field-order", type=int, required=True)
    main.add_argument("--final-width", type=int, required=True)
    main.add_argument("--final-height", type=int, required=True)
    main.add_argument("--display-width", type=int, required=True)
    main.add_argument("--crop-height", type=int, required=True)
    main.add_argument("--no-model", type=int, default=0)
    main.add_argument("--no-chroma-shift", type=int, default=1)
    main.add_argument("--no-cnr", type=int, default=1)
    main.add_argument("--bwdif-repair", type=int, default=0)
    main.add_argument("--no-denoise", type=int, default=1)
    main.add_argument("--deband", type=int, default=0)
    main.add_argument("--input", required=True)
    main.add_argument("--timecodes", required=True)
    main.add_argument("--matches", required=True)
    main.add_argument("--metrics", required=True)
    main.add_argument("--output", required=True)
    main.add_argument("--qtgmc-args", default="")
    main.add_argument("--start", type=float, default=0.0)
    main.add_argument("--end", type=float, default=0.0)
    main.add_argument("--nnsize", type=int, default=1)
    main.add_argument("--nneurons", type=int, default=3)
    main.add_argument("--ediqual", type=int, default=2)
    main.add_argument("--crop-left", type=int, default=0)
    main.add_argument("--crop-right", type=int, default=0)
    main.add_argument("--crop-top", type=int, default=0)
    main.add_argument("--crop-bottom", type=int, default=0)
    main.add_argument("--model", default="none")
    main.add_argument("--tfm-cthresh", type=int, default=9)
    main.add_argument("--tfm-mi", type=int, default=80)
    main.add_argument("--denoise-method", default="dfttest")
    main.add_argument("--denoise-sigma", type=float, default=3.0)
    main.add_argument("--denoise-chroma-sigma", type=float, default=4.5)
    main.add_argument("--denoise-radius", type=int, default=1)
    main.add_argument("--dfttest-sigma", type=float, default=16.0)
    main.add_argument("--dfttest-tbsize", type=int, default=1)
    main.add_argument("--denoise-deblock", type=int, default=0)
    main.add_argument("--deblock-quant", type=int, default=24)
    main.add_argument("--chroma-cleanup", type=int, default=0)
    main.add_argument("--chroma-radius", type=int, default=1)
    main.add_argument("--chroma-threshold", type=int, default=18)
    main.add_argument("--deband-range", type=int, default=15)
    main.add_argument("--deband-thr", type=float, default=4.0)
    main.add_argument("--deband-grain", type=float, default=0.0)
    main.add_argument("--deband-edge-thr", type=int, default=6000)
    main.add_argument("--deband-detail-thr", type=int, default=1200)
    main.add_argument("--deband-feather", type=int, default=2)
    main.add_argument("--artcnn-model", default="ArtCNN_R8F64")
    main.add_argument("--upscale-skip-above", type=int, default=0)
    main.add_argument("--pre-downscale-height", type=int, default=0)
    main.add_argument("--output-max-height", type=int, default=0)
    main.set_defaults(func=build_main)
    return parser


def main() -> int:
    parser = make_parser()
    args = parser.parse_args()
    try:
        args.func(args)
    except (OSError, ValueError) as exc:
        print(f"vpy gen: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
