#!/bin/bash
# ═══════════════════════════════════════════════════════════════════════════════
# VapourSynth Automated Online Installer (macOS Apple Silicon)
# Sets up the Python virtualenv from PyPI, downloads essential nnedi3 weights,
# configures symlinks & MoltenVK ICD, and updates ~/.zshrc.
#
# Usage:
#   ~/.config/mpv/VapourSynth/setup.sh
#
# Heavy optional ONNX models (~1.3 GB: ArtCNN, RealESRGAN, CUGAN, DPIR,
# SCUNet, RIFE) are not included in the repository.
# ═══════════════════════════════════════════════════════════════════════════════

set -euo pipefail

BUNDLE_SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="$HOME/.config/mpv/VapourSynth"
NNEDI3_URL="https://raw.githubusercontent.com/dubhater/vapoursynth-nnedi3/master/src/nnedi3_weights.bin"
NNEDI3_SHA256="27f382430435bb7613deb1c52f3c79c300c9869812cfe29079432a9c82251d42"

echo "═══════════════════════════════════════════════════════════════════════"
echo "  Setting up VapourSynth in: $DEST"
echo "═══════════════════════════════════════════════════════════════════════"

if [ "$(uname -m)" != "arm64" ]; then
    echo "Error: This VapourSynth setup is compiled specifically for Apple Silicon (arm64)." >&2
    exit 1
fi

if ! command -v ffmpeg &>/dev/null; then
    echo "Error: ffmpeg is missing. Please install it via: brew install ffmpeg" >&2
    exit 1
fi

PYTHON=""
for candidate in python3.14 python3.13 python3.12 python3.11 python3; do
    if command -v "$candidate" &>/dev/null; then
        VER=$("$candidate" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)
        MAJOR=$(echo "$VER" | cut -d. -f1)
        MINOR=$(echo "$VER" | cut -d. -f2)
        if [ "${MAJOR:-0}" -ge 3 ] && [ "${MINOR:-0}" -ge 11 ]; then
            PYTHON="$candidate"
            break
        fi
    fi
done

if [ -z "$PYTHON" ]; then
    echo "Error: Python 3.11+ is required." >&2
    exit 1
fi

echo "  Target Python: $($PYTHON --version) ($PYTHON)"

# Ensure directory structure
mkdir -p "$DEST"/{bin,lib,plugins,presets,scripts,models}

# If run from a directory other than $DEST, copy files into $DEST
if [ "$BUNDLE_SRC" != "$DEST" ]; then
    echo "  Deploying files from $BUNDLE_SRC..."
    [ -d "$BUNDLE_SRC/lib" ] && cp -Rf "$BUNDLE_SRC/lib/"* "$DEST/lib/" 2>/dev/null || true
    [ -d "$BUNDLE_SRC/plugins" ] && cp -Rf "$BUNDLE_SRC/plugins/"* "$DEST/plugins/" 2>/dev/null || true
    [ -d "$BUNDLE_SRC/bin" ] && cp -Rf "$BUNDLE_SRC/bin/"* "$DEST/bin/" 2>/dev/null || true
    [ -d "$BUNDLE_SRC/scripts" ] && cp -Rf "$BUNDLE_SRC/scripts/"* "$DEST/scripts/" 2>/dev/null || true
    [ -d "$BUNDLE_SRC/presets" ] && cp -Rf "$BUNDLE_SRC/presets/"* "$DEST/presets/" 2>/dev/null || true
    [ -d "$BUNDLE_SRC/models" ] && cp -Rf "$BUNDLE_SRC/models/"* "$DEST/models/" 2>/dev/null || true
    [ -f "$BUNDLE_SRC/README.md" ] && cp -f "$BUNDLE_SRC/README.md" "$DEST/README.md"
    [ -f "$BUNDLE_SRC/uninstall.sh.zip" ] && cp -f "$BUNDLE_SRC/uninstall.sh.zip" "$DEST/uninstall.sh.zip"
fi

# Ensure executables have +x
for bin in vsprocess vsdetect vstest vspreview; do
    [ -f "$DEST/bin/$bin" ] && chmod +x "$DEST/bin/$bin"
done
rm -f "$DEST/models/nnedi3_weights.bin" "$DEST/bin/vsuninstall"

# Ensure uninstall.sh.zip exists (zipped for safety)
if [ ! -f "$DEST/uninstall.sh.zip" ]; then
    TMP_UN_DIR="$(mktemp -d /tmp/vs_uninst.XXXXXX)"
    cat > "$TMP_UN_DIR/uninstall.sh" << 'UNINSTEOF'
#!/bin/bash
set -euo pipefail
DEST="$HOME/.config/mpv/VapourSynth"
ZSHRC="$HOME/.zshrc"

echo "Uninstalling VapourSynth bundle from: $DEST"
if [ -L "/usr/local/share/nnedi3/nnedi3_weights.bin" ]; then
    TARGET="$(readlink /usr/local/share/nnedi3/nnedi3_weights.bin 2>/dev/null || true)"
    if [[ "$TARGET" == *"$DEST"* ]]; then
        if sudo -n true 2>/dev/null || [ -t 0 ]; then
            sudo rm -f /usr/local/share/nnedi3/nnedi3_weights.bin 2>/dev/null || true
        fi
    fi
fi
if [ -f "$ZSHRC" ]; then
    sed -i '' '/# VapourSynth bundle/,+10d' "$ZSHRC" 2>/dev/null || true
fi
rm -rf "$DEST"
echo "Uninstallation complete. Please restart your terminal."
UNINSTEOF
    chmod +x "$TMP_UN_DIR/uninstall.sh"
    (cd "$TMP_UN_DIR" && zip -mqj "$DEST/uninstall.sh.zip" uninstall.sh)
    rm -rf "$TMP_UN_DIR"
fi

# Link plugins/models -> ../models for vsmlrt
ln -sfn "../models" "$DEST/plugins/models"

# Deduplicate libvulkan: keep real copy in lib/ and link plugins/libvulkan.1.4.341.dylib -> ../lib/libvulkan.dylib
if [ -f "$DEST/lib/libvulkan.dylib" ]; then
    ln -sfn "../lib/libvulkan.dylib" "$DEST/plugins/libvulkan.1.4.341.dylib"
fi

# Patch MoltenVK ICD manifest with portable relative path
if [ -f "$DEST/scripts/MoltenVK_icd.json" ]; then
    sed -i '' 's|"library_path": ".*"|"library_path": "../lib/libMoltenVK.dylib"|' \
        "$DEST/scripts/MoltenVK_icd.json" 2>/dev/null || true
fi

# Ensure nnedi3 weights are present
mkdir -p "$DEST/models/nnedi3"
if [ ! -f "$DEST/models/nnedi3/nnedi3_weights.bin" ]; then
    echo "  Downloading nnedi3_weights.bin..."
    curl -fsSL --retry 3 --connect-timeout 10 "$NNEDI3_URL" -o "$DEST/models/nnedi3/nnedi3_weights.bin" || true
fi

if [ -f "$DEST/models/nnedi3/nnedi3_weights.bin" ]; then
    ACTUAL_SHA=$(shasum -a 256 "$DEST/models/nnedi3/nnedi3_weights.bin" | cut -d' ' -f1)
    if [ "$ACTUAL_SHA" = "$NNEDI3_SHA256" ]; then
        echo "  [ok] nnedi3 weights verified (sha256 match)"
    fi

    # System symlink for nnedi3 plugin
    echo "  Configuring /usr/local/share/nnedi3 symlink (requires sudo)..."
    if sudo -n true 2>/dev/null || [ -t 0 ]; then
        sudo mkdir -p /usr/local/share/nnedi3 2>/dev/null || true
        sudo ln -sf "$DEST/models/nnedi3/nnedi3_weights.bin" /usr/local/share/nnedi3/nnedi3_weights.bin 2>/dev/null || true
    fi
fi

# Setup Python virtual environment
echo "  Configuring Python virtual environment..."
"$PYTHON" -m venv "$DEST/venv" --clear

echo "  Installing verified Python packages from PyPI..."
"$DEST/venv/bin/pip" install --quiet --upgrade pip setuptools wheel

TMP_DEPS="$(mktemp /tmp/vs_deps.XXXXXX)"
cat > "$TMP_DEPS" << 'DEPSEOF'
VapourSynth==79
vstools==3.4.5
vskernels==3.4.4
vsexprtools==1.8.3
vsrgtools==1.9.2
vsmasktools==1.4.3
vsdenoise==2.8.3
vsdeband==1.3.3
vsaa==1.12.3
vsdeinterlace==0.9.3
vsanalog==0.5.0
vsjetengine==2.0.0
vsjetpack==3.0.0
jetpytools==3.2.0
vapoursynth-akarin==1.5.0
vapoursynth-vszip==24.0.0
vapoursynth-znedi3==3.3
vapoursynth-edgemasks==4.1
vapoursynth-mvutensils==10
vapoursynth-zsmooth==0.20.1
vspreview==0.20.1
PyQt6==6.10.2
PyQt6-Qt6==6.10.2
PyQt6_sip==13.10.3
QtPy==2.4.3
QDarkStyle==3.2.3
numpy>=2.0.0
matplotlib>=3.10.0
pillow>=10.0.0
rich>=13.0.0
PyYAML>=6.0.0
requests>=2.31.0
requests-toolbelt>=1.0.0
DEPSEOF

"$DEST/venv/bin/pip" install --quiet -r "$TMP_DEPS"
rm -f "$TMP_DEPS"

# vs_temporalfix (Classic) used by presets/onnx-restore.vpy. --no-deps on purpose:
# its metadata would pull a newer VapourSynth and edgemasks 5.0 (needs API R4.3,
# but VapourSynth 79 is API R4.2), plus onnx, which only the AI-model mode needs.
# Its plugin wheels (edgemasks 4.1, mvutensils, zsmooth) are pinned above.
"$DEST/venv/bin/pip" install --quiet --no-deps vs_temporalfix==2.4.2

# Wire backed-up core dylibs & pip plugins from VapourSynth/{lib,plugins/pip} into the venv
# (reversing the symlink direction keeps the exact binaries tracked outside venv/).
PIP_PY_VER=$(ls -1 "$DEST/venv/lib/" 2>/dev/null | grep -E '^python3\.[0-9]+$' | head -1)
PIP_VS_PKG="$DEST/venv/lib/$PIP_PY_VER/site-packages/vapoursynth"
PIP_VS_PLUGINS="$PIP_VS_PKG/plugins"

if [ -d "$DEST/plugins/pip" ] && [ ! -L "$DEST/plugins/pip" ]; then
    rm -rf "$PIP_VS_PLUGINS"
    ln -sfn "../../../../../plugins/pip" "$PIP_VS_PLUGINS"
    if [ -f "$DEST/models/nnedi3/nnedi3_weights.bin" ]; then
        ln -sfn "../../models/nnedi3/nnedi3_weights.bin" "$DEST/plugins/pip/nnedi3_weights.bin"
    fi
else
    ln -sfn "../venv/lib/$PIP_PY_VER/site-packages/vapoursynth/plugins" "$DEST/plugins/pip"
    if [ -f "$DEST/models/nnedi3/nnedi3_weights.bin" ] && [ -f "$PIP_VS_PLUGINS/nnedi3_weights.bin" ]; then
        ln -sfn "../../../../../../models/nnedi3/nnedi3_weights.bin" "$PIP_VS_PLUGINS/nnedi3_weights.bin"
    fi
fi

# Prefer backed-up VapourSynth core & VSScript dylibs in lib/, linking the venv back to them.
if [ -f "$DEST/lib/libvapoursynth.4.dylib" ]; then
    ln -sfn "../../../../../lib/libvapoursynth.4.dylib" "$PIP_VS_PKG/libvapoursynth.4.dylib"
fi

if [ -f "$DEST/lib/libvapoursynthfilters.dylib" ]; then
    ln -sfn "../../../../../lib/libvapoursynthfilters.dylib" "$PIP_VS_PKG/libvapoursynthfilters.dylib"
fi

if [ -f "$DEST/lib/libvsscript.dylib" ] && [ ! -L "$DEST/lib/libvsscript.dylib" ]; then
    ln -sfn "../../../../../lib/libvsscript.dylib" "$PIP_VS_PKG/libvsscript.dylib"
elif [ -f "$PIP_VS_PKG/libvsscript.dylib" ]; then
    ln -sfn "../venv/lib/$PIP_PY_VER/site-packages/vapoursynth/libvsscript.dylib" "$DEST/lib/libvsscript.dylib"
fi

# Compatibility shim for vspreview with vstools >= 3.4.5
VSTOOLS_INIT=$(ls -1 "$DEST/venv/lib/"*/site-packages/vstools/__init__.py 2>/dev/null | head -1)
if [ -f "$VSTOOLS_INIT" ] && ! grep -q "vs_object = VSObject" "$VSTOOLS_INIT"; then
    echo "" >> "$VSTOOLS_INIT"
    echo "vs_object = VSObject" >> "$VSTOOLS_INIT"
fi

# Update zshrc
ZSHRC="$HOME/.zshrc"
MARKER="# VapourSynth bundle"
PY_VER=$(ls -1 "$DEST/venv/lib/" 2>/dev/null | grep -E '^python3\.[0-9]+$' | head -1)
if ! grep -qF "$MARKER" "$ZSHRC" 2>/dev/null; then
    cat >> "$ZSHRC" << ZSHEOF

$MARKER
export VK_ICD_FILENAMES="\$HOME/.config/mpv/VapourSynth/scripts/MoltenVK_icd.json"
export NNEDI3_WEIGHTS="\$HOME/.config/mpv/VapourSynth/models/nnedi3/nnedi3_weights.bin"
export DYLD_LIBRARY_PATH="\$HOME/.config/mpv/VapourSynth/venv/lib/$PY_VER/site-packages/vapoursynth:\$HOME/.config/mpv/VapourSynth/lib:\${DYLD_LIBRARY_PATH:-}"
export PATH="\$HOME/.config/mpv/VapourSynth/bin:\$PATH"
export PYTHONPATH="\$HOME/.config/mpv/VapourSynth/scripts"
alias vspipe="\$HOME/.config/mpv/VapourSynth/venv/bin/vspipe"
alias vspreview="\$HOME/.config/mpv/VapourSynth/bin/vspreview"
ZSHEOF
fi

echo ""
echo "═══════════════════════════════════════════════════════════════════════"
echo "  VapourSynth installation finished successfully!"
echo "═══════════════════════════════════════════════════════════════════════"
if [ -x "$DEST/bin/vstest" ]; then
    echo "Running self-test (vstest)..."
    "$DEST/bin/vstest" || true
fi
