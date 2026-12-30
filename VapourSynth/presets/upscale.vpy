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
import vsmlrt
from vsmlrt import ArtCNN, ArtCNNModel, Backend, RealESRGAN, RealESRGANModel

_MATRIX_MAP = {1: '709', 5: '470bg', 6: '170m', 9: '2020ncl'}

def _detect_matrix(clip):
    try:
        m = clip.get_frame(0).props.get('_Matrix', 2)
    except Exception:
        m = 2
    return _MATRIX_MAP.get(int(m), '170m' if clip.height <= 576 else '709')

def _resize_to_height(clip, max_height):
    if max_height <= 0 or clip.height <= max_height:
        return clip
    new_h = max_height - max_height % 2
    new_w = int(round(clip.width * (new_h / clip.height)))
    new_w -= new_w % 2
    return core.resize.Spline36(clip, width=new_w, height=new_h)

_MODELS_DIR = os.path.join(BUNDLE, 'models')
_SPAN_MODELS = {
    'balanced':       os.path.join(_MODELS_DIR, 'SPAN', '2x_AnimeJaNai_HD_V3.1_Balanced_SPANF3_b8f64_unshuffle_fp16.onnx'),
    'balanced_sharp': os.path.join(_MODELS_DIR, 'SPAN', '2x_AnimeJaNai_HD_V3.1Sharp1_Balanced_SPANF3_b8f64_unshuffle_fp16.onnx'),
    'perf':           os.path.join(_MODELS_DIR, 'SPAN', '2x_AnimeJaNai_HD_V3.1_Performance_SPANF3_b5f48_unshuffle_fp16.onnx'),
    'perf_sharp':     os.path.join(_MODELS_DIR, 'SPAN', '2x_AnimeJaNai_HD_V3.1Sharp1_Performance_SPANF3_b5f48_unshuffle_fp16.onnx'),
}
_AJN_SD_MODEL = os.path.join(_MODELS_DIR, 'RealESRGANv2', '2x_AnimeJaNai_SD_V1beta34_Compact_1x3xHxW_dyn-HW_strong_fp16_op21_dynamo.onnx')
_ANITOON_MODELS = {
    's': os.path.join(_MODELS_DIR, 'anitoon', '2x_AniToon_RPLKSRS_242500.onnx'),
    'm': os.path.join(_MODELS_DIR, 'anitoon', '2x_AniToon_RPLKSR_197500.onnx'),
}

def apply(clip, engine='artcnn', artcnn_model=ArtCNNModel.ArtCNN_R8F64, span_model='balanced', anitoon_model='s', skip_above_height=0, pre_downscale_height=0, output_max_height=0):
    if engine == 'none' or (skip_above_height > 0 and clip.height > skip_above_height):
        return _resize_to_height(clip, output_max_height)
    if pre_downscale_height > 0:
        clip = _resize_to_height(clip, pre_downscale_height)
    if engine == 'realesrgan':
        engine = 'ani4k'
    is_gray = clip.format.color_family == vs.GRAY
    work_format = clip.format.id
    backend = Backend.ORT_COREML()
    mat = None if is_gray else _detect_matrix(clip)
    if engine == 'artcnn':
        if isinstance(artcnn_model, str):
            try:
                artcnn_model = getattr(ArtCNNModel, artcnn_model)
            except AttributeError as exc:
                raise ValueError(f'Unknown ArtCNN model: {artcnn_model!r}') from exc
        y = clip if is_gray else core.std.ShufflePlanes(clip, 0, vs.GRAY)
        y_float = core.resize.Bicubic(y, format=vs.GRAYS)
        y_up = ArtCNN(y_float, model=artcnn_model, backend=backend)
        y_up16 = core.resize.Bicubic(y_up, format=vs.GRAY16)
        if is_gray:
            return _resize_to_height(y_up16, output_max_height)
        u = core.std.ShufflePlanes(clip, 1, vs.GRAY)
        v = core.std.ShufflePlanes(clip, 2, vs.GRAY)
        u_up16 = core.resize.Spline36(u, width=u.width * 2, height=u.height * 2, format=vs.GRAY16)
        v_up16 = core.resize.Spline36(v, width=v.width * 2, height=v.height * 2, format=vs.GRAY16)
        out = core.std.ShufflePlanes([y_up16, u_up16, v_up16], [0, 0, 0], vs.YUV)
        return _resize_to_height(out, output_max_height)
    if engine == 'anitoon':
        model_path = _ANITOON_MODELS.get(anitoon_model, anitoon_model)
        rgb = core.resize.Bicubic(clip, format=vs.RGBS, matrix_in_s=mat)
        up = core.ort.Model([rgb], network_path=model_path, provider='COREML')
        out = core.resize.Bicubic(up, format=work_format, matrix_s=mat)
        return _resize_to_height(out, output_max_height)
    if engine == 'span':
        model_path = _SPAN_MODELS.get(span_model, span_model)
        rgb = core.resize.Bicubic(clip, format=vs.RGBH, matrix_in_s=mat)
        up = core.ort.Model([rgb], network_path=model_path, provider='COREML', fp16=True)
        out = core.resize.Bicubic(up, format=work_format, matrix_s=mat)
        return _resize_to_height(out, output_max_height)
    if engine == 'animejanai_sd':
        rgb = core.resize.Bicubic(clip, format=vs.RGBH, matrix_in_s=mat)
        up = core.ort.Model([rgb], network_path=_AJN_SD_MODEL, provider='COREML', fp16=True)
        out = core.resize.Bicubic(up, format=work_format, matrix_s=mat)
        return _resize_to_height(out, output_max_height)
    if engine in ('animejanai', 'ani4k'):
        model = RealESRGANModel.animejanaiV3_HD_L1 if engine == 'animejanai' else RealESRGANModel.Ani4Kv2_G6i2_Compact
        rgb = core.resize.Bicubic(clip, format=vs.RGBS, matrix_in_s=mat)
        up = RealESRGAN(rgb, model=model, backend=backend)
        out = core.resize.Bicubic(up, format=work_format, matrix_s=mat)
        return _resize_to_height(out, output_max_height)
    if engine == 'cugan':
        rgb = core.resize.Bicubic(clip, format=vs.RGBS, matrix_in_s=mat)
        up = vsmlrt.CUGAN(rgb, scale=2, backend=backend)
        out = core.resize.Bicubic(up, format=work_format, matrix_s=mat)
        return _resize_to_height(out, output_max_height)
    if engine == 'dpir':
        rgb = core.resize.Bicubic(clip, format=vs.RGBS, matrix_in_s=mat)
        up = vsmlrt.DPIR(rgb, strength=10.0, model=vsmlrt.DPIRModel.drunet_color, backend=backend)
        out = core.resize.Bicubic(up, format=work_format, matrix_s=mat)
        return _resize_to_height(out, output_max_height)
    if engine == 'scunet':
        rgb = core.resize.Bicubic(clip, format=vs.RGBS, matrix_in_s=mat)
        up = vsmlrt.SCUNet(rgb, model=vsmlrt.SCUNetModel.scunet_color_real_psnr, backend=backend)
        out = core.resize.Bicubic(up, format=work_format, matrix_s=mat)
        return _resize_to_height(out, output_max_height)
    raise ValueError(f'Unknown upscale engine: {engine!r}')
