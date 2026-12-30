import os
import sys
BUNDLE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(BUNDLE, 'scripts'))
import vapoursynth as vs
import vsload
core = vs.core
vsload.load(core)
clip = video_in
ud = globals().get('user_data', '')
order = 0 if ud == 'bff' else 1
edeint = core.nnedi3.nnedi3(clip, field=order + 2, nsize=6, nns=1, qual=1)
out = core.tdm.TDeintMod(clip, order=order, mode=1, edeint=edeint)
out.set_output()
