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

def apply(clip, shift=False, shift_x=-0.5, shift_y=0.0, cnr=False, cnr_mode='oxx', un=15, um=25, vn=15, vm=25):
    if shift:
        clip = core.resize.Bicubic(clip, src_left=shift_x, src_top=shift_y, chromaloc_in_s='left', chromaloc_s='left')
    if cnr:
        clip = core.cnr2.Cnr2(clip, mode=cnr_mode, un=un, um=um, vn=vn, vm=vm)
    return clip
