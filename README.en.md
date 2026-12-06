# Aokana EXTRA1 · Native macOS Port

[简体中文](README.md) | [日本語](README.ja.md) | **English**

A native Apple Silicon macOS port of *Aokana: Four Rhythms Across the Blue – EXTRA1* (upgraded from its original Unity 2017.4 Windows x86 build to Unity 2021.3.15f1 arm64 + Metal): pure `arm64` Mach-O and Metal rendering with no Wine, CrossOver, or Rosetta.

This repository contains **no game files**, no Unity binaries, and no compiled shaders. Please purchase a legitimate copy of the game. Building and running only read your game folder in place without modifying it or copying archives into the `.app`.

> Unofficial port, not affiliated with sprite, NekoNyan, HIKARI FIELD, or Unity Technologies.

## How it works

- **Unity 2017.4 → 2021.3.15f1 upgrade**: `scripts/prepare_upgrade_project.py` and `scripts/stage_upgraded_data.py` upgrade the AssetRipper export, 4 TextMeshPro SDF font atlases, RenderTexture formats, and Metal shaders (70 active shaders including `Hidden/VideoDecode`, `Hidden/VideoComposite`, 9 custom shaders, and 11 TMP shaders) to Unity 2021.3.15f1 arm64 Mono while preserving the game's original `Assembly-CSharp.dll` logic.
- **Shared Unity Mono native layer (`unity-mono-port/`)**: `libunitymac.dylib` statically links `libwebp`/`libopus`/`libopusfile` and implements `aokanaproc` + Win32/GDI+ shims; `libsteam_api.dylib` stubs Steamworks (845/845 P/Invoke closure); `UnityMacCore.cs` + `AokanaSpriteProfile.cs` handle POSIX atomic saves, streaming audio recovery, notch-safe fullscreen, 60 fps ProMotion pacing, trackpad stepping/continuous CG scrolling, and graceful `SIGTERM` flushing.
- **Read-only mount**: game `.dat` archives (`sgip_patch.dat`, `adult.dat`, `video_op`, `video_ed`, etc.) are symlink-mounted read-only under `~/Library/Application Support/AokanaEXTRA1/Mount`.

## Tested environment

| Component | Version |
|---|---|
| Mac | Apple M1 Pro (MacBook Pro 16-inch) |
| OS | macOS 27.2.1 (26B131) |
| Xcode | 27.2 (27B52), Apple clang 21.0.0 |
| Tools | `uv`, `mono` (`mcs` only), `spirv-cross`, Unity 2021.3.15f1 (Apple Silicon) |

## Tested game edition

*Aokana EXTRA1* (NekoNyan / HIKARI FIELD, with Simplified Chinese `sgip_patch.dat` and `adult.dat`).

| File | SHA-256 |
|---|---|
| `AokanaEXTRA1_Data/data.unity3d` | `69b37391bd8ebc122bc1ce792c97227e327229a16f78009c31b1bbb9b1a14666` |
| `AokanaEXTRA1_Data/Managed/Assembly-CSharp.dll` | `99ce0fc35724c4f99a631acd53970c96a3e6b51fad98adfd2a739d5654291f42` |

## Building

```sh
export GAME="/path/to/Aokana EXTRA1"   # folder containing AokanaEXTRA1_Data
./stage_unity_runtime.sh               # 1. stage & SHA-256 verify Unity 2021.3.15f1 arm64 runtime
# 2. First-time asset upgrade: export with AssetRipper, then run scripts/prepare_upgrade_project.py, Unity batch build, and scripts/stage_upgraded_data.py -> build/upgraded_data
./build_native.sh                      # 3. build static deps, launcher, libunitymac.dylib, Steam stub & UnityPortRuntime.dll
./build_app.sh                         # 4. bundle, strictly codesign & atomically install ~/Applications/苍之彼方的四重奏 EXTRA1.app
```

- Existing bundles are moved to `~/.Trash` before installing. Once `build/upgraded_data` is staged, Unity Editor and temporary upgrade folders can be removed.

## Running

- Saves, automatic backups, and logs live in `~/Library/Application Support/AokanaEXTRA1/` (`SaveData/`, `Backups/`, `Logs/Player.log`; override with `AOKANA_EX1_HOME` for isolated testing).
- Simplified Chinese menus include Edit (`⌘V` paste into `TMP_InputField`), Display (unique notch-safe `⌃⌘F` fullscreen + default 60 fps ProMotion cap), and Windows `SaveData` import (pre-import ZIP backup + global-only `system.dat` whitelist mode).

## License

[GPL-2.0-or-later](LICENSE). Does not cover the game itself, Unity runtime, or third-party components.
