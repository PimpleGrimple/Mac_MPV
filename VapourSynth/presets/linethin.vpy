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

def apply(clip, depth=10, blur=2, thresh=128):
    return core.warp.AWarpSharp2(clip, thresh=thresh, blur=blur, type=0, depth=depth, chroma=0, planes=[0])
