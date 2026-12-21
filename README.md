<p align="right">
  <a href="README_RU.md"><kbd>🇷🇺 Русский</kbd></a>
  <a href="README.md"><kbd>🇬🇧 English</kbd></a>
</p>

# SIMG3

Your Mac screen or a single window in **DJI Goggles 3** — over USB, with no
firmware flashing, no accounts and no cloud. A software HDMI-input workaround
for FPV simulators on macOS.

![Uncrashed FPV simulator mirrored to DJI Goggles 3](docs/screenshot-uncrashed.jpg)

> **Before you connect.** Enable **OTG** in the goggles menu (in the English UI:
> `Settings → About → OTG Wired Connection`) and connect the goggles to your Mac
> with a data-capable cable. Without OTG, macOS does not see the goggles —
> `adb`, `enable_adb.py` and the app cannot start a session. ADB has to be
> enabled again after every goggles reboot.

## Why SIMG3? (Use cases)

DJI Goggles 3 have **no physical HDMI input**. SIMG3 turns a standard USB data
cable into a low-latency video link from a Mac, so the goggles work as a display
without any hardware modification. It is a software-only **HDMI-in workaround**
for the Goggles 3.

- **FPV simulators on Mac.** Fly in any FPV simulator that runs on macOS —
  Liftoff, Uncrashed, Velocidrone, Tryp FPV, DRL — with the goggles as your
  screen at up to 100 fps. No HDMI-in, no capture card, no extra monitor. Window
  capture (`MIRROR_WINDOW=Uncrashed`) gives a sharp 1:1 1080p picture.
- **A private 1080p, 100 Hz display for work or video.** Use the goggles as a
  personal monitor while travelling, on a plane, or anywhere an external screen
  is impractical. Video is silent for now — there is no audio path yet.
- **Safe and reversible.** No firmware flashing and no permanent root: root ADB
  is enabled only for the current session (the `07/64` method from toolya) and
  must be enabled again after a reboot; files live in `/data/local/tmp`;
  `/system` is untouched; no DJI account or cloud is needed.

**What it does**

- **Streams the Mac screen or a window to the goggles.** 1920×1080, 50 or
  100 fps (the G3 panel runs at 100.079187 Hz — the sender paces to it), H.264
  or H.265, 10–30 Mbps. Hardware VC8000D decoder in the goggles writes straight
  into the video plane. Latency by stream timestamps is about 32 ms (~27 ms
  visible).
- **The stock UI does not get in the way.** The goggles repaint their UI planes
  opaque whenever a button is pressed; `uialpha` clears their alpha and brings
  the stream back (a keeper repeats every 2 s).
- **Control panel** `GogglesStream.app` — one button.
- **ADB** for the current session only, with the `07/64` frame (toolya method);
  nothing is written to `/system`.

## Requirements

- **Connection:** goggles connected to the Mac with a data-capable USB cable,
  with **OTG** enabled in the goggles menu (`Settings → About → OTG Wired
  Connection`).
- **Goggles:** DJI Goggles 3 (E3T ZV902), firmware **01.00.1600** (build 38460).
  Earlier or later versions are untested.
- **Mac:** macOS 14+ on Apple Silicon. ScreenCaptureKit and VideoToolbox.
  Xcode Command Line Tools (`swiftc`) are only needed if you build the sender
  and the app yourself — release assets already include compiled binaries.
- **adb** (platform-tools): `brew install --cask android-platform-tools` or
  your own copy. `mirror.sh` looks for it in `PATH` and in `/opt/homebrew/bin`.
- **Python 3** + `pyusb` + `libusb-package` to enable ADB (installed from
  `tools/requirements.txt`).
- **NDK r27c** — only if you build the goggles binaries yourself; prebuilt ones
  are in `g3/`.

## Ready-made app (no build)

Compiled Mac files are on **[Releases](https://github.com/Masl0v/SIMG3/releases)**
(arm64, macOS 14+):

| File | Contents |
|---|---|
| `SIMG3-macos.zip` | runtime bundle: `GogglesStream.app`, sender `mac/maccap_vt`, goggles binaries, `mirror.sh` and the ADB helper |
| `GogglesStream.app.zip` | the app only — if you already have the other files |

The archives do not include the source code; it is in the [SIMG3 repository](https://github.com/Masl0v/SIMG3).

```bash
unzip SIMG3-macos.zip
cd SIMG3

python3 -m venv tools/.venv
tools/.venv/bin/pip install -r tools/requirements.txt

tools/.venv/bin/python tools/enable_adb.py --enable   # goggles on, OTG on, data cable connected
open GogglesStream.app
```

Nothing to compile: `swiftc` and NDK are not needed. The command line
(`mirror.sh`) still works exactly as before — the app only launches it.

If you downloaded only `GogglesStream.app.zip`, unpack the app next to
`mirror.sh` (in the repository root or in `~/SIMG3`), and copy `mac/maccap_vt`
from `SIMG3-macos.zip` or build it in step 3 below.

**First run.** The app is ad-hoc signed and not notarized, so macOS will say
that the developer cannot be verified:

- right-click `GogglesStream.app` → **Open** → **Open**, or
  `xattr -dr com.apple.quarantine GogglesStream.app`;
- grant **Screen Recording** to the app (not to Terminal) — System Settings →
  Privacy & Security → Screen Recording → enable Goggles Stream, then click
  **Restart application** in the app window.

The permission is tied to the code signature. Within one app version it
survives restarts; after an update (new binary — new signature) the checkbox
may stay on while access is gone. Fix:

```bash
tccutil reset ScreenCapture local.simdisplay.gogglesstream
open GogglesStream.app
```

## Quick start (from source)

```bash
git clone https://github.com/Masl0v/SIMG3.git
cd SIMG3

# 1. Dependencies
python3 -m venv tools/.venv
tools/.venv/bin/pip install -r tools/requirements.txt

# 2. Enable root ADB (goggles on, OTG on, data cable connected!)
tools/.venv/bin/python tools/enable_adb.py --enable

# 3. Build the sender
cd mac
xcrun swiftc -O -o maccap_vt maccap_vt.swift \
  -framework ScreenCaptureKit -framework CoreMedia -framework CoreVideo \
  -framework VideoToolbox -framework CoreImage
cd ..

# 4. Stream
./mirror.sh up
```

On first run macOS asks for **Screen Recording** permission for Terminal (or
for the built app) — grant it and rerun the command.

Capture a window instead of the whole display (on a 16:9 window this is a 1:1
path into the 1920×1080 panel and looks noticeably sharper):

```bash
MIRROR_WINDOW=Uncrashed ./mirror.sh up
(cd mac && ./maccap_vt --list-windows)   # list available windows
```

Instead of steps 3–4 you can build the panel app:

```bash
cd ui && ./build.sh && open ../GogglesStream.app
```

## `mirror.sh` commands

| Command | What it does |
|---|---|
| `./mirror.sh up [fps] [Mbps]` | everything: adb forward, receiver, alpha keeper, sender |
| `./mirror.sh status` | what is running and the last sender line |
| `./mirror.sh stop` | stop the sender, receiver and keeper |
| `./mirror.sh video` | bring the picture back after pressing a goggles button |
| `./mirror.sh fps N [Mbps]` | restart only the sender |
| `./mirror.sh hold` | keep alpha off (debugging) |

Environment variables: `MIRROR_CODEC=hevc`, `MIRROR_WINDOW=Uncrashed` (window
capture), `MIRROR_MBPS`, `MIRROR_KEYFRAME`, `MIRROR_SERIAL`. The full list is in
the header of `mirror.sh`.

## How it works (short)

```
Mac: ScreenCaptureKit → VideoToolbox → TCP :9100 → adb forward → goggles
goggles: g3live → OMX VC8000D → plane 4 (video), 1080p
```

* Goggles panel: VOP0, 1920×1080 @ 100.079187 Hz. Planes: `plane 4 video`
  (order 0), `plane 6 gfx1` (order 1), `plane 5 gfx0` (order 2 — the stock UI;
  its alpha is cleared with `uialpha` so the video shows through).
* `g3live` opens the VC8000D decoder and renderer through OMX IL; buffers are
  returned from `EmptyBufferDone`; there is an HEVC variant.
* `uialpha` zeroes the alpha byte of `gfx0`/`gfx1` (the stock UI repaints
  `gfx0` on button presses — the keeper repeats every 2 s).
* ADB is enabled for the current session only with the `07/64` frame; after a
  reboot it is gone.

## Safety and limitations

- **Nothing is written to firmware.** ADB is per session; files go to
  `/data/local/tmp`; `/system` under dm-verity is not touched.
- This is an unofficial hobby project: it may violate DJI's terms, use it on
  your own hardware and at your own risk.
- **No audio**, no reverse stream (from the goggles to the Mac); macOS only
  (sender).
- Tested on one G3 revision and one firmware, 01.00.1600.

## Layout

```
mac/        maccap_vt.swift (sender)
g3/         goggles sources and prebuilt binaries:
            g3live.*, uialpha.*, logshim.c, fake_inotify.c
ui/         StreamPanel.swift — the GogglesStream.app application
tools/      enable_adb.py (07/64 frame), requirements.txt, release.sh (release build)
docs/       RELEASE_NOTES.md
mirror.sh   stream orchestrator
```

## Building the goggles binaries

You need Android NDK r27c:

```bash
CC=/path/to/android-ndk-r27c/toolchains/llvm/prebuilt/darwin-x86_64/bin/aarch64-linux-android30-clang

$CC -O2 -o g3/uialpha g3/uialpha.c
$CC -shared -fPIC -O2 -o g3/libfake_inotify.so g3/fake_inotify.c
$CC -shared -fPIC -O2 -o g3/liblogshim.so g3/logshim.c
```

`g3live.bin` is a prebuilt binary; its source is in `g3/`.

## Making a release

A `v*` tag builds and publishes the release automatically: GitHub Actions
(`.github/workflows/release.yml`) runs `tools/release.sh`, builds
`mac/maccap_vt` and `GogglesStream.app` (ad-hoc signature, version from the
tag), and attaches `GogglesStream.app.zip` and `SIMG3-macos.zip` with the text
of `docs/RELEASE_NOTES.md`.

```bash
git tag v1.0.2 && git push origin v1.0.2
```

The same manually (without CI):

```bash
tools/release.sh 1.0.2        # → dist/GogglesStream.app.zip, dist/SIMG3-macos.zip
gh release create v1.0.2 dist/*.zip --title "SIMG3 v1.0.2" \
    --notes-file docs/RELEASE_NOTES.md
```

## Credits

- **toolya** (grom-labs/toolya) — the `07/64` ADB-enable method;
  `tools/enable_adb.py` is an independent Python implementation of that method.
  toolya — https://toolya.dev, AGPL-3.0; required notice and attribution are in
  [NOTICE](NOTICE).
- DJI Goggles 3 research (g3unit): ROM/OMX/display planes, `RETAIL_ROOT`.
- **goggles-bridge** (Ammaar-Alam) — the idea and code of the Mac capture
  (ScreenCaptureKit + VideoToolbox), USB transport on MI04, DUML V1 parsing;
  GPL-3.0, license text in [LICENSES/GPL-3.0.txt](LICENSES/GPL-3.0.txt).
- `dji-goggles3-display-unit` (ggurov) — the `07/64` frame for root ADB, USB
  network map, `/proc/display` and display plane work.

## License

GNU AGPL v3.0 — see [LICENSE](LICENSE); the source code is in the
[SIMG3 repository](https://github.com/Masl0v/SIMG3). Third-party notices and licenses are in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md); toolya's required notice is in
[NOTICE](NOTICE). This project is not affiliated with DJI. DJI and DJI Goggles
are trademarks of SZ DJI Technology Co., Ltd.

© 2026 Masl0v.
