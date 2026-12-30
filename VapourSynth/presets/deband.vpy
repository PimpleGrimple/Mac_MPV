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

def build_detail_mask(clip, is_gray, edge_thr=6000, detail_thr=1200, feather=2):
    luma = clip if is_gray else core.std.ShufflePlanes(clip, 0, vs.GRAY)
    ret = core.retinex.MSRCP(luma, sigma=[50, 200, 350], upper_thr=0.005)
    edges = core.edgemasks.Kirsch(ret)
    edges = core.std.Binarize(edges, threshold=edge_thr)
    detail = core.std.Expr([core.std.Maximum(luma), core.std.Minimum(luma)], 'x y -')
    detail = core.std.Binarize(detail, threshold=detail_thr)
    mask = core.std.Expr([edges, detail], 'x y max')
    mask = core.std.Maximum(mask)
    if feather > 0:
        mask = core.std.BoxBlur(mask, hradius=feather, vradius=feather)
    return mask

def apply(clip, range=15, thr=4.0, grain=0.0, sample_mode=6, blur_first=1, edge_thr=6000, detail_thr=1200, feather=2, adaptive_grain=0.0, adaptive_luma_scaling=12.0):
    is_gray = clip.format.color_family == vs.GRAY
    mask = build_detail_mask(clip, is_gray, edge_thr=edge_thr, detail_thr=detail_thr, feather=feather)
    debanded = core.vszip.Deband(clip, range=range, thr=thr, grain=grain, sample_mode=sample_mode, blur_first=blur_first, dynamic_grain=1 if grain > 0 else 0, keep_tv_range=1)
    out = core.std.MaskedMerge(debanded, clip, mask, planes=0)
    if adaptive_grain > 0:
        adg_mask = core.adg.Mask(out if is_gray else core.std.ShufflePlanes(out, 0, vs.GRAY), luma_scaling=adaptive_luma_scaling)
        grained = core.grain.Add(out, var=adaptive_grain, uvar=0.0, constant=False)
        out = core.std.MaskedMerge(out, grained, adg_mask, planes=0)
    return out
