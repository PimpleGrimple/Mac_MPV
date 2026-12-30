> [!NOTE]  
> Not tested on MacBook Pro. If you know a confirmed working setup for HDR passthrough on MBP, please open an issue or PR.

---

## Table of Contents

1. [System Dependencies](#1-system-dependencies)
2. [Installation & Setup](#2-installation--setup)
3. [MPV Launcher (`mpv-launcher.py`) & System Integration](#3-mpv-launcher-mpv-launcherpy--system-integration)
4. [Browser Extension & Native Messaging](#4-browser-extension--native-messaging)
5. [Scripts & Automation Suite](#5-scripts--automation-suite)
6. [Credits & References](#6-credits--references)
7. [License](#7-license)

---

## 1. System Dependencies

### Homebrew & Packages
If Homebrew is not installed yet, install it first (this also installs Xcode Command Line Tools):
```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
eval "$(/opt/homebrew/bin/brew shellenv 2>/dev/null || /usr/local/bin/brew shellenv)"
```

Then install the required CLI packages:
```bash
brew install yt-dlp ffmpeg deno alass subliminal mkvtoolnix displayplacer
```

| Package | Required By | Purpose |
| :--- | :--- | :--- |
| `yt-dlp` | ModernX, SelectFormat, Cookie Cache, Launcher | Media stream extraction & format selection |
| `ffmpeg` | ReplayGain, SmartCut, AutoSubSync, Remux, VapourSynth | Loudness scanning, GOP trimming, subtitle sync, remuxing, video processing |
| `deno` | yt-dlp | Fast JavaScript engine for YouTube extraction challenges |
| `alass` | AutoSubSync (`scripts/autosubsync/`) | Voice-activity subtitle synchronization |
| `subliminal` | Subtitles (`scripts/subtitles/`) | Subtitle searching & download |
| `mkvtoolnix` | Chapter Maker (`scripts/chapter_maker.lua`), VapourSynth (`vsprocess`) | Chapter embedding, MKV metadata editing, and VFR timecodes |
| `displayplacer` | Native Resolution (`scripts/native_res.lua`) | Switches macOS display mode to native HiDPI during focused fullscreen |

### Python Environments
* **SmartCut**:
  ```bash
  python3 -m venv ~/.local/pipx/venvs/smartcut
  ~/.local/pipx/venvs/smartcut/bin/pip install av bitstring numpy pillow tqdm
  ```
* **VapourSynth** (Apple Silicon / Python 3.11+): Installed automatically via `~/.config/mpv/VapourSynth/setup.sh` (creates `~/.config/mpv/VapourSynth/venv` and installs verified packages from PyPI).

---

## 2. Installation & Setup

1. **Clone the Configuration**:
   - **Full setup (mpv + VapourSynth, default):**
     ```bash
     git clone https://github.com/PimpleGrimple/Mac_MPV.git ~/.config/mpv
     ```
   - **mpv only (no VapourSynth binaries):**
     ```bash
     git clone -b mpv --single-branch https://github.com/PimpleGrimple/Mac_MPV.git ~/.config/mpv
     ```
   - **VapourSynth only:**
     ```bash
     git clone -b vs --single-branch https://github.com/PimpleGrimple/Mac_MPV.git ~/.config/mpv/VapourSynth
     ```
   Then make the launcher executable:
   ```bash
   chmod +x ~/.config/mpv/MediaBlocker/mpv-launcher.py
   ```

2. **Install MPV App**:
   Install MPV via Homebrew or place `mpv.app` into `/Applications`:
   ```bash
   brew install --cask mpv
   ```

3. **Install Fonts**:
   Unpack `fonts.zip` and open the fonts to install them into Font Book:
   ```bash
   unzip -o ~/.config/mpv/fonts.zip -d ~/.config/mpv/
   ```
   Install `fluent-system-icons.ttf`, `Segoe UI Semibold.ttf`, `AOTFShinGoProMedium.otf`, and accompanying fonts from `~/.config/mpv/fonts/`.

4. **Directory Setup & Aliases**:
   Create screenshot/config folders and symlinks:
   ```bash
   mkdir -p ~/.config/yt-dlp ~/Pictures/mpv/screenshots
   ln -s ~/Pictures/mpv ~/.config/mpv/screenshot
   ln -s ~/.config/yt-dlp/config ~/.config/mpv/"ytdlp config"
   ```

5. **Configure yt-dlp**:
   ```bash
   cat << 'EOF' > ~/.config/yt-dlp/config
   # Anti-Bot & Auth
   #--extractor-args "youtubepot-wpc:browser_path=/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
   #--impersonate chrome
   --cookies "~/.config/mpv/cache/scripts/cookies.txt"
   #--mark-watched # not working

   # Network Stability
   --force-ipv4
   --retries 10
   --fragment-retries 10
   --socket-timeout 30
   --concurrent-fragments 4
   --compat-options allow-unsafe-ext
   #--downloader=ffmpeg
   #--format="bestvideo[height<=?1440]+bestaudio/best"

   # Post-Processing & Output
   --embed-thumbnail
   --embed-metadata
   --embed-subs
   --sub-langs "en.*,-live_chat"
   --no-write-comments
   --remux-video mkv
   --merge-output-format mkv
   EOF
   ```

6. **Install VapourSynth (Integrated Video Processing & Cadence Detection)**:
   Run the online installer (Apple Silicon / Python 3.11+ required):
   ```bash
   chmod +x ~/.config/mpv/VapourSynth/setup.sh
   ~/.config/mpv/VapourSynth/setup.sh
   source ~/.zshrc
   ```
   This script:
   - Creates `~/.config/mpv/VapourSynth/venv` and installs the pinned VapourSynth packages from PyPI (no bundled wheels in git).
   - Downloads and verifies the essential `nnedi3_weights.bin` weights (~13 MB) and configures `/usr/local/share/nnedi3/nnedi3_weights.bin`.
   - Wires the venv back to the backed-up core dylibs (`lib/libvapoursynth.4.dylib`, `lib/libvapoursynthfilters.dylib`, `lib/libvsscript.dylib`) and pip plugins (`plugins/pip/`), sets up `plugins/models` and `libvulkan`, patches `MoltenVK_icd.json`, and appends the environment variables/aliases to `~/.zshrc`.
   - Runs `vstest` to verify the installation.

   > [!NOTE]
   > Heavy optional ONNX AI models (~1.3 GB: ArtCNN, RealESRGAN, CUGAN, DPIR, SCUNet, RIFE) are excluded from the repository. See [`VapourSynth/README.md`](VapourSynth/README.md) for full tool docs and optional model placement.
   > For live `--vf=vapoursynth` playback inside `mpv.app`, use an mpv build with VapourSynth support (see `archive/build-mpv-custom.sh`).

7. **Set Up macOS Quick Action / Keybind**:
   Create the Automator Quick Action(s) as documented in [Section 3](#3-mpv-launcher-mpv-launcherpy--system-integration) and assign hotkeys in **System Settings** → **Keyboard** → **Keyboard Shortcuts...** → **Services** → **General**.

---

## 3. MPV Launcher (`mpv-launcher.py`) & System Integration

`mpv-launcher.py` handles application launching (`open -n -b io.mpv`), single-instance IPC queuing (`~/.config/mpv/cache/fallback.sock`), optical disc mounting, and browser native messaging.

### Automator Quick Actions

You can set up either (or both) of these Quick Actions in **Automator.app**:

* **1. Universal Hotkey (Finder + Clipboard Fallback)**  
  - In Automator: create a **Quick Action**, set workflow receives **no input** in **any application**.
  - Add **Run Shell Script** (`/bin/zsh`):
    ```zsh
    $HOME/.config/mpv/MediaBlocker/mpv-launcher.py
    ```
  - **Behavior**: Checks highlighted items in Finder, or falls back to playing clipboard URLs/paths via macOS `pbpaste`.  
  - *Trade-off*: Can occasionally be inconsistent at reading Finder selection, and will not appear in Finder's right-click context menu.

* **2. Finder Right-Click Menu (Direct Selection)**  
  - In Automator: create a **Quick Action**, set workflow receives **files or folders** in **Finder.app**.
  - Add **Run Shell Script** (`/bin/zsh`, pass input **as arguments**):
    ```zsh
    "$HOME/.config/mpv/MediaBlocker/mpv-launcher.py" "$@"
    ```
  - **Behavior**: Appears directly in Finder's right-click menu (**Quick Actions** → **MPV**) and reliably opens the selected files/folders.  
  - *Trade-off*: Disables the clipboard fallback function because input is strictly bound to selected files.

Assign shortcuts for either service in **System Settings** → **Keyboard** → **Keyboard Shortcuts** → **Services** → **General**.

### DVD & Blu-ray Auto-Mount
Folders containing `VIDEO_TS` or `BDMV` are automatically mounted via `--dvd-device=... dvd://` or `--bluray-device=... bluray://`.

---

## 4. Browser Extension & Native Messaging

* **Media Blocker (`MediaBlocker/`)**: Unpacked Manifest V3 extension in `~/.config/mpv/MediaBlocker/` (merges Stream Detector and Play in MPV into one extension).
  - Intercepts stream requests (`.m3u8`, `.mpd`, `.mp4`) before web players load. Provides quality/bitrate selection, codec inspection (AV1, HEVC, VP9, H.264), direct stream playback, and `#MBSTREAM` payload copying.
  - Adds a one-click **Play in MPV** button on YouTube, context menu options, and toolbar popup (`Alt+M` popup menu, `Alt+P` play active tab).

### Setup

1. **Load Extension in Chrome**:
   - Open `chrome://extensions` and enable **Developer mode**.
   - Click **Load unpacked** and select `~/.config/mpv/MediaBlocker/`.

2. **Register Native Messaging Host**:
```bash
mkdir -p ~/Library/Application\ Support/Google/Chrome/NativeMessagingHosts
cat << EOF > ~/Library/Application\ Support/Google/Chrome/NativeMessagingHosts/com.playinmpv.host.json
{
  "name": "com.playinmpv.host",
  "description": "MPV Launcher Native Messaging Host",
  "path": "$HOME/.config/mpv/MediaBlocker/mpv-launcher.py",
  "type": "stdio",
  "allowed_origins": [
    "chrome-extension://jejmniblnialndgjpkpfammnohfgljdi/"
  ]
}
EOF
```
> [!NOTE]
> A fixed public key is embedded in `manifest.json`, ensuring the extension ID (`jejmniblnialndgjpkpfammnohfgljdi`) stays identical across all machines.

---

## 5. Scripts & Automation Suite

* **VapourSynth (`VapourSynth/`)**:
  - Integrated Apple Silicon VapourSynth environment for cadence detection, deinterlacing, restoration, HDR analysis (`hdr_analyse.py`), and offline processing.
  - CLI tools: `vsprocess` (restoration/deinterlace pipeline), `vsdetect` (cadence & media scanner), `vstest` (diagnostic suite), `vspreview` (interactive script previewer).
  - Setup & docs: run `~/.config/mpv/VapourSynth/setup.sh`; see [`VapourSynth/README.md`](VapourSynth/README.md) for full documentation. Legacy packaging scripts are archived in `archive/vapoursynth/`.
* **deint.lua**:
  - Bound to `D` (cycle deinterlace chain: auto, telecine, bob, mix, hybrid, off) and `Ctrl+d` (rescan cadence). Runs cadence analysis via `VapourSynth/bin/vsdetect` and uses `VapourSynth/models/nnedi3/nnedi3_weights.bin` and `VapourSynth/presets/tdeintmod.vpy`.
  - Automatically applies the best mpv filters and chains to deinterlace.
* **smartcut**:
  - Frame-accurate lossless cutter. Re-encodes only GOP-boundary edges with CRF 10 and stream-copies intermediate frames.
  - `k`: Mark A / Mark B → trigger background cut | `K`: Cycle modes (`smartcut`, `compress`, `pansmash`, `gif`) | `` ` `` (backtick): Process console.
* **remux**:
  - Lossless remuxing and track manager via `ffmpeg -c copy`. Reorders and toggles video, audio, and subtitle tracks, delays, chapters, and font attachments.
  - `Ctrl+R`: Export / toggle menu.
* **auto_skip**:
  Consolidates all segment skipping into one engine:
  - **aniskip.lua**: Skips anime opening and ending sequences via the AniSkip API (`Alt+s` / `ENTER`).
  - **sponsorblock.lua**: Skips YouTube sponsor segments, intros, outros, and self-promotion.
  - **theintrodb.lua**: Skips TV show intro sequences using community timestamps.
  - **localchapters.lua**: Matches chapter titles for local opening/ending skips.
  - `Alt+s`: Toggle auto-skip | `Alt+R`: Force rescan.
* **auto_brightness (`scripts/auto_brightness/`)**:
  - Automatically adjusts display backlight and `target-peak` for SDR, inverse tone mapping, and HDR on Liquid Retina / XDR displays (`main.lua`).
  - **CABC (Content-Adaptive Backlight Control) `[WIP]`**: Dynamic per-scene backlight dimming paired with reciprocal `OUTPUT`-stage shader gain compensation (`cabc.lua`, `cabc_gain.hook`, `hdr_analyse.py`) via pre-analyzed HDR curves or live Dolby Vision / HDR10+ metadata.
  - `Alt+b`: Toggle CABC HUD | `Ctrl+g`: Toggle gain compensation | `Alt+h` / `Alt+H`: Toggle highlights | `Alt+x` / `Alt+X`: Export HDR metadata.
* **lut.lua**: Switch `.cube` / `.3dl` color grading LUTs in `~/.config/mpv/luts/` (`e` / `E`).
* **battery.lua**: Monitors power state via `pmset` and toggles between high-power shaders and efficient battery profiles (`B`).
* **replaygain.lua**: EBU R128 loudness normalization scanning via `ffmpeg` to `-14 LUFS`.
  - `meta+s`: Scan current file | `meta+i`: Show stats | `meta+up`/`meta+down`: ±0.1 dB | `meta+b`: Hardbake tags | `meta+r`: Reset.
* **subtitles (`scripts/subtitles/`)**: Modular subtitle & lyrics suite (`main.lua`, `subliminal.lua`, `youtube.lua`, `lyrics.lua`) with Subliminal search, YouTube auto-captioning, and synchronized karaoke lyrics via Musixmatch & LRCLIB.
  - On `s` (`input.conf`): `s` visibility, `Alt+s` / `Alt+S` next / previous track, `Ctrl+s` search online, `Ctrl+S` type the search, `S` pick from results, `Ctrl+Alt+s` type then pick. auto_skip toggle is `Alt+k`.
* **normalize_font.lua**: Normalizes ASS/SSA subtitle font family names to avoid missing/broken font fallbacks.
* **native_res.lua**: Switches macOS display scaling to native HiDPI (via `displayplacer`) while mpv is in native fullscreen and focused, eliminating the final downscale so 2× upscalers match panel pixels directly.
* **frc (`scripts/frc/`)**: Lightweight Apple Silicon FRC (`enableDither`) controller (`frc-ctl` + `main.lua`, configured via `script-opts/frc.conf`) paired to mpv's `dither` option so mpv handles temporal dithering without double-dithering.
  - `script-message frc-toggle` / `frc-enable` / `frc-disable` / `frc-status` (commented template in `input.conf`).
* **Track selection** (`scripts/subtitles/selection.lua`, options in `subtitles.conf`): picks the embedded/external track matching `slang` and the audio language (full dialogue for foreign audio, signs/forced otherwise). Inactive unless `slang` is set.
  - Downloads use the same language (first `slang` entry, else English). Offline tests: `zsh archive/test_subtitles.sh`.
* **autosubsync**: Voice-activity subtitle synchronization against audio track via `alass` (`n`).
* **sub_pause.lua**: Auto-pause at start of subtitle (`"`), auto-pause at end of subtitle (`'`), jump to next subtitle line (`;`), replay line (`l`).
* **sub_skip.lua**: Auto-skip or speed-up gaps between subtitle lines (`\` toggle, `|` switch speed/seek mode).
* **styles.lua**: Interactive on-screen menu (`g-u`), forward (`u`), backward (`U`), reset default (`Ctrl+u` / `g-U`) for cycling custom subtitle font styles and appearance presets defined in `styles.conf`.
* **chapter_maker.lua**:
  - Interactive chapter creation, splitting, A-B loop conversion, renaming, and MKV embedding via `mkvpropedit`.
  - `c`: Split chapter | `Alt+m`: Mark A-B chapter | `Alt+r`: Rename chapter | `Alt+d`: Remove chapter | `Alt+z`: Undo | `Alt+e`: Export sidecar | `Alt+w`: Embed into MKV.
* **modernx.lua**: Fluent-design on-screen controller with seekbar hover thumbnails (`thumbfast.lua`).
* **thumbfast.lua**: On-the-fly seekbar thumbnail generation.
* **selectformat.lua**: In-player quality and stream selector for YouTube and multi-track media (`y`).
* **playlist_manager.lua**: Interactive playlist navigation and file management via `mp.input` (`meta+p`: Menu | `meta+f`: Favorite | `meta+W`: Watch later | `ctrl+e`: Export playlist).
* **screenshot_folder.lua**: Saves titled screenshots to media-specific folders and copies directly to clipboard (`j`: Video frame grab | `Alt+j`: Screenshot with subtitles | `J`: Window screenshot).
* **copypaste.lua**: Clipboard stream URL pasting and path copying (`meta+c`: Copy path/URL or active subtitle | `meta+v`: Paste and play | `meta+alt+c`: Copy timestamp).
* **pip.lua**: Toggles borderless, aspect-locked floating window (`Alt+p` / `π`).
* **auto_save.lua**: Persists playback position, selected audio track, and subtitle track across sessions.
* **cookie_cache.lua**: Extracts and caches browser cookies for yt-dlp playback.
* **keybind-visualizer.lua**: Interactive on-screen keyboard map (`3` / `F6`). Displays all active keybindings and modifier combinations (`Ctrl+`, `Shift+`, `Alt+`, `Meta+`) read live from `input.conf`. Hover over any key to inspect its bindings, or type directly into the search bar to filter by key name, modifier, command, or description.

---

## 6. Credits & References

- **Base Setup**: [zydezu/mpvconfig](https://github.com/zydezu/mpvconfig)
- **Shaders, Profiles & LUTs**: [hooke007/mpv_PlayKit](https://github.com/hooke007/mpv_PlayKit)
- **Shaders, Profiles**: [he2a/mpv-config](https://github.com/he2a/mpv-config)
- **Scripts, Profiles & Layouts**: [v-amorim/moonlight-mpv](https://github.com/v-amorim/moonlight-mpv)
- **AltScale**: [garamond13/AltScale](https://github.com/garamond13/AltScale)
- **libplacebo Metal Fork**: [ab300819/libplacebo (metal-backend)](https://github.com/ab300819/libplacebo/tree/metal-backend)
- **The Stream Detector**: [54ac/stream-detector](https://github.com/54ac/stream-detector) (stream detection basis for Media Blocker)
- **Play in MPV Extension**: [franciscobecheli/play-in-mpv](https://github.com/franciscobecheli/play-in-mpv) by Francisco Becheli (native host bridge and player integration basis for Media Blocker)
- **SmartCut**: [skeskinen/smartcut](https://github.com/skeskinen/smartcut)
- **AutoSubSync**: [joaquinteixeira/mpv-autosubsync](https://github.com/joaquinteixeira/mpv-autosubsync) & [kaegi/alass](https://github.com/kaegi/alass)
- **SponsorBlock**: [Ajayyy/SponsorBlock](https://github.com/ajayyy/SponsorBlock) & [po5/mpv_sponsorblock](https://github.com/po5/mpv_sponsorblock)
- **Thumbfast**: [po5/thumbfast](https://github.com/po5/thumbfast)
- **SelectFormat**: [koonix/mpv-selectformat](https://github.com/koonix/mpv-selectformat)
- **Subliminal**: [Diaoul/subliminal](https://github.com/Diaoul/subliminal)
- **Subskip & Subpause**: [Ben-Kerman/mpv-sub-scripts](https://github.com/Ben-Kerman/mpv-sub-scripts)
- **FRC**: https://github.com/aiaf/Stillcolor

---

## 7. License

This configuration, custom scripts, and extensions are licensed under the [MIT License](LICENSE). Third-party scripts, shaders, and tools remain licensed under their respective original terms.
