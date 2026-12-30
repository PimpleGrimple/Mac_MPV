import atexit
import os
import sys
BUNDLE = os.path.expanduser('~/.config/mpv/VapourSynth')
_SCRIPTS_DIR = os.path.join(BUNDLE, 'scripts')
if _SCRIPTS_DIR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR)
import vsload
import vapoursynth as vs
core = vs.core
vsload.load(core)
from vsmlrt import ArtCNNModel
p_denoise = vsload.preset('denoise')
p_linethin = vsload.preset('linethin')
p_deband = vsload.preset('deband')
p_upscale = vsload.preset('upscale')
SRC_FILE = os.path.expanduser('~/path/to/input.mkv')
U_SHIFT_X, U_SHIFT_Y = (0.0, 0.0)
V_SHIFT_X, V_SHIFT_Y = (0.0, 0.0)
ENABLE_DEBLOCK = False
DEBLOCK_QUANT = 24
ENABLE_DENOISE = False
DENOISE_METHOD = 'vbm3d'
BM3D_SIGMA = 3.0
BM3D_CHROMA_SIGMA = 4.5
BM3D_RADIUS = 1
DFTTEST_SIGMA = 6.0
DFTTEST_TBSIZE = 3
ENABLE_CHROMA_CLEANUP = False
ENABLE_QTGMC_REPAIR = False
QTGMC_PRESET = 'Slower'
ENABLE_LINE_THINNING = False
AWARP_DEPTH = 10
ENABLE_DEBAND = False
DEBAND_RANGE = 15
DEBAND_THR = 4.0
DEBAND_EDGE_THR = 6000
DEBAND_DETAIL_THR = 1200
DEBAND_FEATHER = 2
UPSCALE_ENGINE = 'artcnn'
ARTCNN_MODEL = ArtCNNModel.ArtCNN_R8F64
ENABLE_HD_SKIP = True
HD_SKIP_HEIGHT = 720
ENABLE_PRE_DOWNSCALE = False
PRE_DOWNSCALE_HEIGHT = 720
ENABLE_OUTPUT_CAP = False
OUTPUT_MAX_HEIGHT = 1440
ENABLE_TEMPORALFIX = True
TEMPORALFIX_STAGE = 'after'
TEMPORALFIX_STRENGTH = 500
TEMPORALFIX_TR = 6
ENABLE_CAS = False
CAS_SHARPNESS = 0.5
ENABLE_POST_GRAIN = False
POST_GRAIN_VAR = 0.25
POST_GRAIN_LUMA_SCALING = 12.0

def finish(clip):
    clip.set_output()

def resolve_formats(fmt):
    if fmt is None or fmt.sample_type != vs.INTEGER or fmt.bits_per_sample < 8 or (fmt.color_family not in (vs.YUV, vs.GRAY)):
        return (None, None)
    if fmt.color_family == vs.GRAY:
        out_fmt = vs.GRAY10 if fmt.bits_per_sample <= 10 else vs.GRAY16
        return (vs.GRAY16, out_fmt)
    layouts = {(1, 1): (vs.YUV420P16, vs.YUV420P10), (1, 0): (vs.YUV422P16, vs.YUV422P10), (0, 0): (vs.YUV444P16, vs.YUV444P10)}
    pair = layouts.get((fmt.subsampling_w, fmt.subsampling_h))
    if pair is None:
        return (None, None)
    work_fmt, ten_bit_fmt = pair
    out_fmt = ten_bit_fmt if fmt.bits_per_sample <= 10 else work_fmt
    return (work_fmt, out_fmt)

def shift_chroma_plane(plane, shift_x, shift_y):
    if shift_x == 0.0 and shift_y == 0.0:
        return plane
    pad = 8
    padded = core.std.AddBorders(plane, left=pad, right=pad, top=pad, bottom=pad)
    return core.resize.Spline36(padded, width=plane.width, height=plane.height, src_left=pad + shift_x, src_top=pad + shift_y, src_width=plane.width, src_height=plane.height)
if 'video_in' in globals():
    src = video_in
else:
    atexit.register(lambda: os._exit(0))
    if os.path.exists(SRC_FILE):
        src = core.bs.VideoSource(SRC_FILE, cachepath=os.path.expanduser('~/.cache/bsindex'))
    else:
        src = core.std.BlankClip(format=vs.YUV420P8, width=720, height=480, length=300, fpsnum=24, fpsden=1)
work_format, output_format = resolve_formats(src.format)
if work_format is None:
    finish(src)
else:
    is_gray = src.format.color_family == vs.GRAY
    clip = core.resize.Bicubic(src, format=work_format)
    if not is_gray and any((U_SHIFT_X, U_SHIFT_Y, V_SHIFT_X, V_SHIFT_Y)):
        y = core.std.ShufflePlanes(clip, 0, vs.GRAY)
        u = shift_chroma_plane(core.std.ShufflePlanes(clip, 1, vs.GRAY), U_SHIFT_X, U_SHIFT_Y)
        v = shift_chroma_plane(core.std.ShufflePlanes(clip, 2, vs.GRAY), V_SHIFT_X, V_SHIFT_Y)
        clip = core.std.ShufflePlanes([y, u, v], [0, 0, 0], vs.YUV)
    if ENABLE_DEBLOCK or ENABLE_DENOISE or ENABLE_CHROMA_CLEANUP:
        clip = p_denoise.apply(clip, method=DENOISE_METHOD if ENABLE_DENOISE else 'none', sigma=BM3D_SIGMA, chroma_sigma=BM3D_CHROMA_SIGMA, radius=BM3D_RADIUS, dfttest_sigma=DFTTEST_SIGMA, dfttest_tbsize=DFTTEST_TBSIZE, deblock=ENABLE_DEBLOCK, deblock_quant=DEBLOCK_QUANT, chroma_cleanup=ENABLE_CHROMA_CLEANUP)
    if ENABLE_QTGMC_REPAIR:
        import havsfunc as haf
        clip = haf.QTGMC(clip, Preset=QTGMC_PRESET, InputType=1, EZDenoise=0.0)
    if ENABLE_LINE_THINNING:
        clip = p_linethin.apply(clip, depth=AWARP_DEPTH)
    if ENABLE_DEBAND:
        clip = p_deband.apply(clip, range=DEBAND_RANGE, thr=DEBAND_THR, grain=0.0, edge_thr=DEBAND_EDGE_THR, detail_thr=DEBAND_DETAIL_THR, feather=DEBAND_FEATHER)
    if ENABLE_TEMPORALFIX and TEMPORALFIX_STAGE == 'before':
        import vs_temporalfix
        clip = vs_temporalfix.classic(clip, strength=TEMPORALFIX_STRENGTH, tr=TEMPORALFIX_TR)
    clip = p_upscale.apply(clip, engine=UPSCALE_ENGINE, artcnn_model=ARTCNN_MODEL, skip_above_height=HD_SKIP_HEIGHT if ENABLE_HD_SKIP else 0, pre_downscale_height=PRE_DOWNSCALE_HEIGHT if ENABLE_PRE_DOWNSCALE else 0, output_max_height=OUTPUT_MAX_HEIGHT if ENABLE_OUTPUT_CAP else 0)
    if ENABLE_TEMPORALFIX and TEMPORALFIX_STAGE == 'after':
        import vs_temporalfix
        clip = vs_temporalfix.classic(clip, strength=TEMPORALFIX_STRENGTH, tr=TEMPORALFIX_TR)
    if ENABLE_CAS:
        clip = core.cas.CAS(clip, sharpness=CAS_SHARPNESS)
    if ENABLE_POST_GRAIN:
        adg_mask = core.adg.Mask(clip if is_gray else core.std.ShufflePlanes(clip, 0, vs.GRAY), luma_scaling=POST_GRAIN_LUMA_SCALING)
        grained = core.grain.Add(clip, var=POST_GRAIN_VAR, uvar=0.0, constant=False)
        clip = core.std.MaskedMerge(clip, grained, adg_mask, planes=0)
    out = core.resize.Bicubic(clip, format=output_format, dither_type='error_diffusion')
    out = core.std.SetFrameProp(out, prop='_SARNum', intval=1)
    out = core.std.SetFrameProp(out, prop='_SARDen', intval=1)
    finish(out)
