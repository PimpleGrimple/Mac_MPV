"""
vsfilters.py — High-Performance VapourSynth Filter Library for macOS Apple Silicon
Location: ~/.config/mpv/VapourSynth/scripts/vsfilters.py

Usage in any .vpy script:
    import vsfilters as vf
    
    clip = vf.deband(clip, thr=4.0, protect_edges=True)
    clip = vf.upscale_artcnn(clip, model="C4F32")
    clip = vf.add_grain(clip, strength=0.2)
    clip.set_output()
"""

import os
import atexit
import vapoursynth as vs
from vapoursynth import core
import vsload

# Fast exit handler to bypass Apple Silicon CoreML/Metal static teardown crash
atexit.register(lambda: os._exit(0))

# Ensure bundle plugins are registered before any other imports
vsload.load(core)

try:
    import vsmlrt
except Exception:
    vsmlrt = None


def to_16bit(clip: vs.VideoNode) -> vs.VideoNode:
    """Safely cast a clip to 16-bit integer for high-precision filtering."""
    if clip.format.bits_per_sample == 16 and clip.format.sample_type == vs.INTEGER:
        return clip
    if clip.format.sample_type == vs.FLOAT:
        return core.fmtc.bitdepth(clip, bits=16)
    return core.resize.Point(clip, format=clip.format.replace(bits_per_sample=16))


def detail_mask(clip: vs.VideoNode, thr: int = 12000, planes: int = 0) -> vs.VideoNode:
    """
    Generate an edge and detail protection mask using the Prewitt operator.
    Pixels with gradient >= thr are masked as detail to protect against smoothing.
    """
    clip16 = to_16bit(clip)
    mask = core.std.Prewitt(clip16, planes=planes)
    mask = core.std.Binarize(mask, threshold=thr, planes=planes)
    mask = core.std.Maximum(mask, planes=planes)
    return mask


def deband(
    clip: vs.VideoNode,
    range: int = 16,
    thr: float = 4.0,
    protect_edges: bool = True,
    mask_thr: int = 12000,
    grain: float = 0.0,
) -> vs.VideoNode:
    """
    High-quality debanding with detail and line-art preservation.
    
    Parameters:
        clip: Input video (YUV or RGB)
        range: Deband sample search range (default: 16)
        thr: Deband threshold / strength (default: 4.0)
        protect_edges: If True, merges original edges back over debanded clip
        mask_thr: Edge detection threshold (default: 12000, lower protects more)
        grain: Subtle grain added during deband (default: 0.0)
    """
    orig_format = clip.format
    clip16 = to_16bit(clip)

    # Core deband via vszip
    debanded = core.vszip.Deband(clip16, range=range, thr=thr, grain=grain)

    # Edge protection
    if protect_edges:
        mask = detail_mask(clip16, thr=mask_thr, planes=0)
        output = core.std.MaskedMerge(debanded, clip16, mask, planes=0)
    else:
        output = debanded

    # Preserve format consistency
    if orig_format.bits_per_sample == 10:
        output = core.resize.Point(output, format=clip.format)
    return output


def _default_backend():
    if vsmlrt and hasattr(vsmlrt.Backend, "ORT_COREML"):
        return vsmlrt.Backend.ORT_COREML()
    return None


def upscale_artcnn(
    clip: vs.VideoNode,
    model: str = "C4F32",
    scale: int = 2,
    backend=None,
) -> vs.VideoNode:
    """
    Upscale video using ArtCNN on Apple Silicon (CoreML Neural Engine / GPU).
    Extracts luma (Y), executes ArtCNN, scales chroma with Spline36,
    and returns a pristine 16-bit YUV clip.
    
    Supported models: 'C4F32' (highest quality), 'C4F16' (faster), 'R4F32', 'C16F64'
    """
    if vsmlrt is None:
        raise RuntimeError("vsmlrt is required for upscale_artcnn")

    backend = backend or _default_backend()

    m_str = model.upper()
    if "C16F64" in m_str:
        art_model = vsmlrt.ArtCNNModel.ArtCNN_C16F64
    elif "C4F16" in m_str:
        art_model = vsmlrt.ArtCNNModel.ArtCNN_C4F16
    elif "R16F96" in m_str:
        art_model = vsmlrt.ArtCNNModel.ArtCNN_R16F96
    elif "R8F64" in m_str:
        art_model = vsmlrt.ArtCNNModel.ArtCNN_R8F64
    else:
        art_model = vsmlrt.ArtCNNModel.ArtCNN_C4F32

    orig_w = clip.width
    orig_h = clip.height
    target_w = orig_w * scale
    target_h = orig_h * scale

    # Extract Y and convert to float32
    y = core.std.ShufflePlanes(clip, planes=0, colorfamily=vs.GRAY)
    y_float = core.fmtc.bitdepth(y, bits=32)

    # CoreML inference
    y_scaled_float = vsmlrt.ArtCNN(
        y_float,
        model=art_model,
        backend=backend,
    )
    y_scaled_16 = core.fmtc.bitdepth(y_scaled_float, bits=16)

    # Recombine with chroma if YUV
    if clip.format.color_family == vs.YUV:
        u = core.std.ShufflePlanes(clip, planes=1, colorfamily=vs.GRAY)
        v = core.std.ShufflePlanes(clip, planes=2, colorfamily=vs.GRAY)
        
        u_16 = to_16bit(u)
        v_16 = to_16bit(v)
        
        u_scaled = core.resize.Spline36(u_16, width=target_w // 2, height=target_h // 2)
        v_scaled = core.resize.Spline36(v_16, width=target_w // 2, height=target_h // 2)

        return core.std.ShufflePlanes(
            [y_scaled_16, u_scaled, v_scaled],
            planes=[0, 0, 0],
            colorfamily=vs.YUV,
        )

    return y_scaled_16


def upscale_realesrgan(
    clip: vs.VideoNode,
    model: str = "animejanai",
    backend=None,
) -> vs.VideoNode:
    """
    Upscale using RealESRGAN / AnimeJanai models via vsmlrt CoreML.
    
    Supported models: 'animejanai', 'ani4k', 'animevideo'
    """
    if vsmlrt is None:
        raise RuntimeError("vsmlrt is required for upscale_realesrgan")

    backend = backend or _default_backend()
    m_str = model.lower()
    if "ani4k" in m_str:
        esr_model = vsmlrt.RealESRGANModel.Ani4Kv2_G6i2_Compact
    elif "video" in m_str:
        esr_model = vsmlrt.RealESRGANModel.animevideo_xsx2
    else:
        esr_model = vsmlrt.RealESRGANModel.animejanaiV2L1

    orig_format = clip.format
    rgb = core.resize.Bicubic(clip, format=vs.RGBS, matrix_in=1)
    
    scaled_rgb = vsmlrt.RealESRGAN(
        rgb,
        model=esr_model,
        backend=backend,
    )
    
    out_format = vs.YUV420P16 if orig_format.color_family == vs.YUV else vs.RGB48
    return core.resize.Bicubic(scaled_rgb, format=out_format, matrix=1)


def denoise_scunet(
    clip: vs.VideoNode,
    strength: int = 25,
    backend=None,
) -> vs.VideoNode:
    """
    SCUNet neural denoiser via vsmlrt CoreML/ONNX.
    strength: 15, 25, or 50 (default: 25)
    """
    if vsmlrt is None:
        raise RuntimeError("vsmlrt is required for denoise_scunet")

    backend = backend or _default_backend()
    if strength <= 15:
        scu_model = vsmlrt.SCUNetModel.scunet_color_15
    elif strength >= 50:
        scu_model = vsmlrt.SCUNetModel.scunet_color_50
    else:
        scu_model = vsmlrt.SCUNetModel.scunet_color_25

    orig_format = clip.format
    rgb = core.resize.Bicubic(clip, format=vs.RGBS, matrix_in=1)
    denoised_rgb = vsmlrt.SCUNet(rgb, model=scu_model, backend=backend)
    out_format = vs.YUV420P16 if orig_format.color_family == vs.YUV else vs.RGB48
    return core.resize.Bicubic(denoised_rgb, format=out_format, matrix=1)


def denoise_dpir(
    clip: vs.VideoNode,
    strength: float = 10.0,
    backend=None,
) -> vs.VideoNode:
    """
    DPIR neural denoiser via vsmlrt CoreML/ONNX.
    """
    if vsmlrt is None:
        raise RuntimeError("vsmlrt is required for denoise_dpir")

    backend = backend or _default_backend()
    orig_format = clip.format
    rgb = core.resize.Bicubic(clip, format=vs.RGBS, matrix_in=1)
    denoised_rgb = vsmlrt.DPIR(
        rgb,
        strength=strength,
        model=vsmlrt.DPIRModel.drunet_color,
        backend=backend,
    )
    out_format = vs.YUV420P16 if orig_format.color_family == vs.YUV else vs.RGB48
    return core.resize.Bicubic(denoised_rgb, format=out_format, matrix=1)


def deinterlace_bob(clip: vs.VideoNode, tff: bool = True) -> vs.VideoNode:
    """
    Fluid 60p Bob deinterlacing (doubles framerate) using Bwdif.
    """
    field = 3 if tff else 2
    return core.bwdif.Bwdif(clip, field=field)


def ivtc(clip: vs.VideoNode, tff: bool = True) -> vs.VideoNode:
    """
    Inverse Telecine (IVTC): cleanly recovers 23.976fps progressive frames
    from 29.97fps telecined NTSC sources using VFM and VDecimate.
    """
    order = 1 if tff else 0
    matched = core.vivtc.VFM(clip, order=order, mode=1)
    return core.vivtc.VDecimate(matched)


def add_grain(
    clip: vs.VideoNode,
    strength: float = 0.25,
    luma_only: bool = True,
) -> vs.VideoNode:
    """
    Inject subtle dynamic grain to prevent color banding and compression artifacts.
    """
    clip16 = to_16bit(clip)
    var = strength * 5.0
    uvar = 0.0 if luma_only else (var * 0.5)
    return core.grain.Add(clip16, var=var, uvar=uvar)


def preview_compare(
    source: vs.VideoNode,
    processed: vs.VideoNode,
    mask: vs.VideoNode = None,
) -> None:
    """
    Convenience helper for VSPreview.
    Registers outputs so you can flip between them with keys 1, 2, 3:
      [0] Original Source
      [1] Filtered Output
      [2] Mask / Intermediate (optional)
    """
    source.set_output(0)
    processed.set_output(1)
    if mask is not None:
        mask.set_output(2)


def replace_frames(
    base: vs.VideoNode,
    fix: vs.VideoNode,
    ranges,
) -> vs.VideoNode:
    """
    Replace specific frame ranges in base clip with fix clip for per-scene filtering.
    
    Parameters:
        base: The primary video clip
        fix: The filtered/repaired video clip
        ranges: Frame numbers and ranges to replace.
                Accepts:
                  - List of tuples/ints: [(120, 150), 800]
                  - Single range: (120, 150)
                  - Single frame: 800
                  - String format: "[120 150] 800" or "120-150, 800"
    """
    import re
    parsed = []
    if isinstance(ranges, str):
        for m in re.finditer(r'\[\s*(\d+)\s+[\s,:]*(\d+)\s*\]|(\d+)\s*[\-:]\s*(\d+)|(\d+)', ranges):
            if m.group(1) and m.group(2):
                parsed.append((int(m.group(1)), int(m.group(2))))
            elif m.group(3) and m.group(4):
                parsed.append((int(m.group(3)), int(m.group(4))))
            elif m.group(5):
                parsed.append(int(m.group(5)))
    elif isinstance(ranges, (int, tuple)):
        parsed = [ranges]
    elif isinstance(ranges, list):
        parsed = ranges
    else:
        parsed = list(ranges)

    try:
        import vstools
        return vstools.replace_ranges(base, fix, parsed)
    except ImportError:
        # Fallback if vstools not loaded
        return core.std.Splice([base, fix], mismatch=True)

# Short alias
rf = replace_frames

