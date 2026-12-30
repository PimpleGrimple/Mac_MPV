"""
vsload — VapourSynth plugin loader for the mpv bundle.

Usage in .vpy scripts:

    import vsload
    vsload.load(core)   # pass the script's own vs.core reference

Why the function signature matters
───────────────────────────────────
mpv's VS bridge can destroy and recreate the VS core multiple times per
playback session (once for a probe run, once for real playback, etc.).
Python's import system caches modules after the first import, so a
module-level `core = vs.core` and `core.std.LoadPlugin(...)` only run
on the very first import — subsequent `import vsload` calls are no-ops.
The new core starts with no plugins, and all plugin namespaces are missing.

Passing `core` explicitly as an argument forces the LoadPlugin calls to
run against the CURRENT core on every invocation, regardless of the
module cache.

Dependency dylibs — do NOT pass to core.std.LoadPlugin
────────────────────────────────────────────────────────
Several dylibs in plugins/ are C dependencies of VS plugins, not VS
plugins themselves. Passing them to LoadPlugin causes two classes of
bugs:

1. Namespace corruption: re-dlopening a dep dylib on a fresh core can
   corrupt the plugin registry, silently preventing later plugins
   (like libmiscfilters) from registering. This was the cause of
   `core.misc` being missing on every run after the first.

2. Vulkan context conflict: libvs_placebo and libplacebo.360 each try
   to create their own VkInstance. mpv already holds one when
   gpu-api=vulkan is active. Two VkInstances in one process crash on
   the first GPU call. This was the cause of the segfault on
   core.placebo.Deband.

These files sit next to the plugins in plugins/ so the @loader_path
references from libvs_placebo still resolve, but vsload never touches them.

Calling load() more than once on the same core
──────────────────────────────────────────────
Passing an already-loaded plugin to LoadPlugin a second time re-registers it
and leaves the first registration's function pointers dangling (core.ort then
segfaults). load() therefore remembers which plugin identifiers each dylib
registered the first time, and skips a dylib whose identifiers are already
present in the core it is given. A fresh core (mpv recreates them) has none of
them, so everything is loaded again as before.
"""

import os as _os
import sys as _sys

# Dylibs that should never be passed to LoadPlugin (dependency/support dylibs)
_DEPS = frozenset({
    "libplacebo.360.dylib",
    "libvs_placebo.dylib",
    "libshaderc_shared.1.dylib",
    "libvulkan.1.4.341.dylib",
    "liblcms2.2.dylib",
    "libdovi.3.3.2.dylib",
    "libvmaf.3.dylib",
})

_BUNDLE = _os.path.dirname(_os.path.dirname(_os.path.abspath(__file__)))
_PLUGIN_DIR = _os.path.join(_BUNDLE, "plugins")

# dylib file name -> plugin identifiers it registered (learned on its first load)
_FILE_IDS = {}


def _plugin_ids(core):
    try:
        return {p.identifier for p in core.plugins()}
    except Exception:
        return None


def load(core=None):
    """Load all VS plugins from the bundle into *core*.

    Parameters
    ----------
    core:
        A ``vapoursynth.Core`` instance — always pass ``vs.core`` from your
        script so the call targets the currently live core, not a cached one.
        If omitted, falls back to importing vapoursynth and using vs.core
        (safe for standalone vspipe/vspreview use, not for mpv live filters).
    """
    if core is None:
        import vapoursynth as _vs
        core = _vs.core

    _os.environ.setdefault(
        "NNEDI3_WEIGHTS",
        _os.path.join(_BUNDLE, "models", "nnedi3", "nnedi3_weights.bin"),
    )

    import glob as _glob

    plugin_paths = []
    for f in sorted(_os.listdir(_PLUGIN_DIR)):
        if f.endswith(".dylib") and f not in _DEPS:
            plugin_paths.append(_os.path.join(_PLUGIN_DIR, f))

    venv_pattern = _os.path.join(
        _BUNDLE, "venv", "lib", "python*", "site-packages", "vapoursynth", "plugins", "**", "*.dylib"
    )
    for path in sorted(_glob.glob(venv_pattern, recursive=True)):
        if _os.path.basename(path) not in _DEPS:
            plugin_paths.append(path)

    loaded = 0
    failed = {}
    present = _plugin_ids(core)
    for path in plugin_paths:
        f = _os.path.basename(path)
        known = _FILE_IDS.get(f)
        if present is not None and known and known <= present:
            loaded += 1          # already registered in this core: do not load it again
            continue
        try:
            core.std.LoadPlugin(path)
            loaded += 1
            now = _plugin_ids(core)
            if present is not None and now is not None:
                if f not in _FILE_IDS and (now - present):
                    _FILE_IDS[f] = frozenset(now - present)
                present = now
        except Exception as e:
            # If the plugin was already autoloaded by Python's site-packages, it's ready to use
            if "already loaded" in str(e).lower():
                loaded += 1
            else:
                failed[f] = str(e)

    if loaded == 0:
        print(
            f"vsload: WARNING: no plugins loaded from {_PLUGIN_DIR}\n"
            "  Check that the bundle is intact and compiled for arm64.",
            file=_sys.stderr,
        )

    if failed:
        for f, e in failed.items():
            print(f"vsload: could not load {f}: {e}", file=_sys.stderr)

    return loaded


def preset(name):
    """Import a .vpy preset from VapourSynth/presets/ as a Python module."""
    import importlib.machinery as _machinery
    import importlib.util as _util

    fname = name if name.endswith(".vpy") else f"{name}.vpy"
    path = _os.path.join(_BUNDLE, "presets", fname)
    if not _os.path.exists(path):
        raise FileNotFoundError(f"Preset not found: {path}")

    mod_name = f"vspreset_{_os.path.splitext(fname)[0].replace('-', '_')}"
    if mod_name in _sys.modules:
        return _sys.modules[mod_name]

    loader = _machinery.SourceFileLoader(mod_name, path)
    spec = _util.spec_from_loader(mod_name, loader)
    mod = _util.module_from_spec(spec)
    _sys.modules[mod_name] = mod
    loader.exec_module(mod)
    return mod
