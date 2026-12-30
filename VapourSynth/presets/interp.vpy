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

_MATRIX_MAP = {1: '709', 5: '470bg', 6: '170m', 9: '2020ncl'}

def _detect_matrix(clip):
    try:
        m = clip.get_frame(0).props.get('_Matrix', 2)
    except Exception:
        m = 2
    return _MATRIX_MAP.get(int(m), '170m' if clip.height <= 576 else '709')

def _mvtools_fps(clip, target_fps=60):
    sup = core.mv.Super(clip, pel=2, hpad=16, vpad=16, rfilter=4)
    bv = core.mv.Analyse(sup, isb=True, blksize=16, overlap=8, truemotion=True)
    fv = core.mv.Analyse(sup, isb=False, blksize=16, overlap=8, truemotion=True)
    return core.mv.FlowFPS(clip, sup, bv, fv, num=int(target_fps), den=1, mask=2)

def apply(clip, method='mvtools', target_fps=60, src_fps=None, rife_multi=2, rife_model='v4_25'):
    if method == 'none':
        return clip
    if method == 'mvtools':
        return _mvtools_fps(clip, target_fps=target_fps)
    if method == 'svp':
        # LIMITATION: SVPFlow (svp1.Super) only supports 8-bit YUV420P8 or YUV444P8.
        # Auto-route >8-bit clips to mvtools so bit depth is never silently lost.
        # Use method='svp_8bit' to force SVPFlow with 8-bit conversion.
        if clip.format.bits_per_sample > 8:
            return _mvtools_fps(clip, target_fps=target_fps)
        method = 'svp_8bit'
    if method == 'svp_8bit':
        orig_fmt = clip.format.id
        work = clip if orig_fmt == vs.YUV420P8 else core.resize.Bicubic(clip, format=vs.YUV420P8)
        fps = src_fps or (clip.fps_num / clip.fps_den if clip.fps_den else 24.0)
        super_params = '{pel:2,gpu:0,scale:{up:2}}'
        analyse_params = '{block:{w:16,h:16,overlap:2},main:{search:{coarse:{distance:-8,bad:{sad:2000}},type:4}},refine:[{thsad:250}]}'
        smooth_params = f'{{rate:{{num:{int(target_fps)},den:1,abs:true}},algo:13,mask:{{cover:80,area:30,area_sharp:0.75}},scene:{{mode:0}}}}'
        sup = core.svp1.Super(work, super_params)
        vec = core.svp1.Analyse(sup['clip'], sup['data'], work, analyse_params)
        out = core.svp2.SmoothFps(work, sup['clip'], sup['data'], vec['clip'], vec['data'], smooth_params, src=work, fps=fps)
        return out if out.format.id == orig_fmt else core.resize.Bicubic(out, format=orig_fmt)
    if method == 'rife':
        import vsmlrt
        from vsmlrt import Backend, RIFE, RIFEModel
        model_enum = getattr(RIFEModel, rife_model, RIFEModel.v4_25_lite) if isinstance(rife_model, str) else rife_model
        orig_fmt = clip.format.id
        mat = _detect_matrix(clip)
        sc_clip = core.misc.SCDetect(clip, threshold=0.15)
        rgb = core.resize.Bicubic(sc_clip, format=vs.RGBS, matrix_in_s=mat)
        interp = RIFE(rgb, multi=rife_multi, model=model_enum, backend=Backend.ORT_COREML(), sc=True)
        return core.resize.Bicubic(interp, format=orig_fmt, matrix_s=mat)
    raise ValueError(f'Unknown interp method: {method!r}')
