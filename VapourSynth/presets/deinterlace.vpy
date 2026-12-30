import os
import sys
BUNDLE = os.path.expanduser('~/.config/mpv/VapourSynth')
_SCRIPTS_DIR = os.path.join(BUNDLE, 'scripts')
if _SCRIPTS_DIR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR)
import vsload
import vapoursynth as vs
import havsfunc as haf
core = vs.core
vsload.load(core)

def qtgmc_bob(clip, field_order=1, nnsize=1, nneurons=3, ediqual=2, nnedi3fix=False, preset='Slower', sharpness=0, fps_divisor=1):
    kwargs = {'Preset': preset, 'TFF': bool(field_order), 'EdiMode': 'EEDI3+NNEDI3', 'NNSize': int(nnsize), 'NNeurons': int(nneurons), 'EdiQual': int(ediqual), 'Sharpness': sharpness, 'FPSDivisor': int(fps_divisor)}
    if nnedi3fix:
        kwargs.update(TR0=0, TR1=0, TR2=0)
    else:
        kwargs.update(SourceMatch=3, Lossless=2)
    return haf.QTGMC(clip, **kwargs)

def bwdif_bob(clip, field_order=1):
    return core.bwdif.Bwdif(clip, field=3 if field_order else 2)

def apply(clip, mode='0', field_order=1, bwdif=False, nnsize=1, nneurons=3, ediqual=2, nnedi3fix=False):
    mode = str(mode)
    if mode == '0' or mode == '3':
        return clip
    if mode == '1':
        matched = core.vivtc.VFM(clip, order=field_order, mode=1, micmatch=2)
        return core.vivtc.VDecimate(matched)
    if mode == '2':
        return qtgmc_bob(clip, field_order, nnsize, nneurons, ediqual, nnedi3fix, fps_divisor=1)
    if mode == '2b':
        return bwdif_bob(clip, field_order)
    if mode == '4':
        matched = core.vivtc.VFM(clip, order=field_order, mode=1, micmatch=2, cthresh=10, mi=60)
        if bwdif:
            deint_bob = bwdif_bob(matched, field_order)
        else:
            deint_bob = qtgmc_bob(matched, field_order, nnsize, nneurons, ediqual, nnedi3fix, sharpness=0, fps_divisor=1)
        prog_doubled = core.std.Interleave([matched, matched])

        def pick_bob(n, f):
            return deint_bob if f.props.get('_Combed', 0) > 0 else prog_doubled
        return core.std.FrameEval(deint_bob, pick_bob, prop_src=[prog_doubled])
    raise ValueError(f'Unknown deinterlace mode: {mode!r}')
