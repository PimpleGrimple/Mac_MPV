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

def _work_16bit(clip):
    fmt = clip.format
    if fmt.sample_type != vs.INTEGER or fmt.color_family not in (vs.GRAY, vs.YUV):
        raise ValueError('Denoising requires integer YUV or GRAY input')
    if fmt.color_family == vs.GRAY:
        target = vs.GRAY16
    else:
        formats = {(1, 1): vs.YUV420P16, (1, 0): vs.YUV422P16, (0, 0): vs.YUV444P16}
        target = formats.get((fmt.subsampling_w, fmt.subsampling_h))
        if target is None:
            raise ValueError('Unsupported YUV subsampling for denoising')
    return clip if fmt.id == target else core.resize.Bicubic(clip, format=target)

def _bm3d_plane(plane, sigma, temporal, profile, radius):
    if temporal:
        p_f = core.resize.Bicubic(plane, format=vs.GRAYS)
        basic = core.bm3d.VBasic(p_f, profile=profile, sigma=[sigma], radius=radius)
        basic = core.bm3d.VAggregate(basic, radius=radius, sample=1)
        final = core.bm3d.VFinal(p_f, basic, profile=profile, sigma=[sigma], radius=radius)
        p_f = core.bm3d.VAggregate(final, radius=radius, sample=1)
        return core.resize.Bicubic(p_f, format=vs.GRAY16)
    basic = core.bm3d.Basic(plane, profile=profile, sigma=[sigma])
    return core.bm3d.Final(plane, basic, profile=profile, sigma=[sigma])

def apply(clip, method='vbm3d', sigma=3.0, chroma_sigma=4.5, radius=1, dfttest_sigma=6.0, dfttest_tbsize=3, dfttest_source_bits=8, deblock=False, deblock_quant=24, chroma_cleanup=False, chroma_radius=1, chroma_threshold=18):
    source_bits = clip.format.bits_per_sample
    is_gray = clip.format.color_family == vs.GRAY
    clip = _work_16bit(clip)
    if deblock and deblock_quant > 0:
        clip = core.deblock.Deblock(clip, quant=deblock_quant, planes=[0] if is_gray else [0, 1, 2])
    if method in ('vbm3d', 'bm3d'):
        temporal = method == 'vbm3d'
        if is_gray:
            clip = _bm3d_plane(clip, sigma, temporal, 'high', radius)
        else:
            y = _bm3d_plane(core.std.ShufflePlanes(clip, 0, vs.GRAY), sigma, temporal, 'high', radius)
            u = _bm3d_plane(core.std.ShufflePlanes(clip, 1, vs.GRAY), chroma_sigma, temporal, 'high', radius)
            v = _bm3d_plane(core.std.ShufflePlanes(clip, 2, vs.GRAY), chroma_sigma, temporal, 'high', radius)
            clip = core.std.ShufflePlanes([y, u, v], [0, 0, 0], vs.YUV)
    elif method == 'bm3d_fast':
        y = clip if is_gray else core.std.ShufflePlanes(clip, 0, vs.GRAY)
        y = core.bm3d.Basic(y, profile='fast', sigma=[sigma])
        clip = y if is_gray else core.std.ShufflePlanes([y, clip, clip], [0, 1, 2], vs.YUV)
    elif method == 'dfttest':
        scale_bits = source_bits if dfttest_source_bits == 'auto' else int(dfttest_source_bits)
        if not 8 <= scale_bits <= 16:
            raise ValueError('DFTTest source bit depth must be between 8 and 16')
        scale = 2.0 ** (16 - scale_bits)
        dft_s = dfttest_sigma * scale ** 2
        planes = [0] if is_gray else [0, 1, 2]
        clip = core.dfttest.DFTTest(clip, ftype=0, sigma=dft_s, tbsize=dfttest_tbsize, tmode=0, planes=planes)
    elif method != 'none':
        raise ValueError(f'Unknown denoise method: {method!r}')
    if chroma_cleanup and (not is_gray):
        clip = core.zsmooth.SmartMedian(clip, radius=[0, chroma_radius, chroma_radius], threshold=[0, chroma_threshold, chroma_threshold], scalep=True, planes=[1, 2])
    return clip
