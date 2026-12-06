#!/bin/zsh
# Compile native Mach-O components (<EXEC_NAME>, libunitymac.dylib, optional libsteam_api.dylib)
# and managed bootstrap assembly (UnityPortRuntime.dll) with strict zero-warning flags
# (-Wall -Wextra -Werror and mcs -warnaserror+).
set -euo pipefail

SHARED_ROOT="${0:A:h}"
source "$SHARED_ROOT/lib_port_env.zsh"

MCS="${MCS:-$(command -v mcs || true)}"
[[ -x "$MCS" ]] || { echo "ERROR: mcs not found (brew install mono)" >&2; exit 1; }

V="$(resolve_unity_runtime)" || {
  echo "ERROR: Unity $UNITY_VERSION runtime missing (run stage_unity_runtime.sh or set UNITY_RUNTIME_DIR)" >&2
  exit 1
}

GAME_MANAGED="${GAME_MANAGED:-$GAME/$DATA_SUBDIR/Managed}"
[[ -d "$GAME_MANAGED" ]] || { echo "ERROR: game Managed dir not found: $GAME_MANAGED" >&2; exit 1; }

O="${NATIVE_OUT_DIR:-$PROJ_DIR/build/native}"
mkdir -p "$O"

SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
CF=(-arch arm64 -mmacosx-version-min=13.0 -isysroot "$SDK_PATH" -O2 -Wall -Wextra -Werror)

# 1. Native platform library: libunitymac.dylib
NATIVE_SRCS=("$SHARED_ROOT/core/unity_mac_core.m")
NATIVE_INC=("-I$SHARED_ROOT/core")
NATIVE_LIBS=()
CS_SRCS=("$SHARED_ROOT/core/UnityMacCore.cs")

if [[ "$PORT_PROFILE" == "aokana_sprite" ]]; then
  D="${DEPS_DIR:-$PROJ_DIR/build/deps}"
  if [[ ! -f "$D/lib/libopus.a" || ! -f "$D/lib/libwebp.a" ]]; then
    PROJ_DIR="$PROJ_DIR" DEPS_OUT_DIR="$D" DEPS_CACHE_DIR="${DEPS_CACHE_DIR:-}" \
      "$SHARED_ROOT/profiles/aokana_sprite/build_deps.sh"
  fi
  NATIVE_SRCS+=("$SHARED_ROOT/profiles/aokana_sprite/aokana_sprite_native.m")
  NATIVE_INC+=("-I$D/include" "-I$D/include/opus")
  NATIVE_LIBS+=(
    "$D/lib/libopusfile.a"
    "$D/lib/libopus.a"
    "$D/lib/libogg.a"
    "$D/lib/libwebp.a"
    "$D/lib/libsharpyuv.a"
  )
  CS_SRCS+=("$SHARED_ROOT/profiles/aokana_sprite/AokanaSpriteProfile.cs")
elif [[ "$PORT_PROFILE" != "generic" ]]; then
  echo "ERROR: unknown PORT_PROFILE='$PORT_PROFILE' (expected generic | aokana_sprite)" >&2
  exit 1
fi

clang "${CF[@]}" -fobjc-arc -fvisibility=hidden -dynamiclib \
  "${NATIVE_INC[@]}" \
  -install_name @rpath/libunitymac.dylib \
  -o "$O/libunitymac.dylib" \
  "${NATIVE_SRCS[@]}" \
  "${NATIVE_LIBS[@]}" \
  -framework AppKit -framework ImageIO -framework Accelerate -framework UniformTypeIdentifiers -framework CoreGraphics

# 2. Optional Steamworks stub: libsteam_api.dylib (auto-skipped if game has no steam_api P/Invokes)
python3 -I "$SHARED_ROOT/core/gen_steam_stub.py" "$GAME_MANAGED" "$O/steam_api_stub.c"
if [[ -f "$O/steam_api_stub.c" ]]; then
  clang "${CF[@]}" -fvisibility=hidden -dynamiclib \
    -install_name @rpath/libsteam_api.dylib \
    -o "$O/libsteam_api.dylib" "$O/steam_api_stub.c"
else
  rm -f "$O/libsteam_api.dylib"
fi

# 3. Native launcher: <EXEC_NAME> (CFBundleExecutable)
PORT_CFG_H="$O/port_config_gen.h"
SUPPORT_DIR="$SUPPORT_DIR" DATA_SUBDIR="$DATA_SUBDIR" PROBE_FILE="$PROBE_FILE" \
GAME_DIR_DEFAULT="$GAME_DIR_DEFAULT" SAVE_SUBDIR="$SAVE_SUBDIR" \
GLOBAL_SAVE_FILES="${GLOBAL_SAVE_FILES:-}" SLOT_SAVE_PREFIX="${SLOT_SAVE_PREFIX:-}" \
CANONICAL_SLOT_PREFIX="${CANONICAL_SLOT_PREFIX:-}" HOME_ENV_VAR="$HOME_ENV_VAR" \
FONT_BUNDLE_REL="${FONT_BUNDLE_REL:-}" MOUNT_EXTRA_FILES="${MOUNT_EXTRA_FILES:-}" \
TITLE_BGM_NAME="${TITLE_BGM_NAME:-}" \
python3 -I - "$PORT_CFG_H" <<'PY'
import json, os, sys

home = os.path.expanduser("~")
default_folder = os.environ.get("GAME_DIR_DEFAULT", "")
if home and default_folder.startswith(home + "/"):
    default_folder = "~/" + default_folder[len(home) + 1 :]

pairs = [
    ("PORT_CFG_SUPPORT_DIR", os.environ.get("SUPPORT_DIR", "UnityGame")),
    ("PORT_CFG_DATA_SUBDIR", os.environ.get("DATA_SUBDIR", "Game_Data")),
    ("PORT_CFG_PROBE_FILE", os.environ.get("PROBE_FILE", "data.unity3d")),
    ("PORT_CFG_DEFAULT_FOLDER", default_folder),
    ("PORT_CFG_SAVE_SUBDIR", os.environ.get("SAVE_SUBDIR", "SaveData")),
    ("PORT_CFG_GLOBAL_SAVE_FILES", os.environ.get("GLOBAL_SAVE_FILES", "system.dat")),
    ("PORT_CFG_SLOT_SAVE_PREFIX", os.environ.get("SLOT_SAVE_PREFIX", "")),
    ("PORT_CFG_CANONICAL_SLOT_PREFIX", os.environ.get("CANONICAL_SLOT_PREFIX", "")),
    ("PORT_CFG_HOME_ENV", os.environ.get("HOME_ENV_VAR", "UNITY_PORT_HOME")),
    ("PORT_CFG_FONT_BUNDLE_REL", os.environ.get("FONT_BUNDLE_REL", "")),
    ("PORT_CFG_MOUNT_EXTRA_FILES", os.environ.get("MOUNT_EXTRA_FILES", "")),
    ("PORT_CFG_TITLE_BGM", os.environ.get("TITLE_BGM_NAME", "")),
]
lines = ["// Auto-generated from port.env by build_native.sh"]
for k, v in pairs:
    lines.append(f"#define {k} {json.dumps(v, ensure_ascii=False)}")
open(sys.argv[1], "w", encoding="utf-8").write("\n".join(lines) + "\n")
PY

LAUNCHER_CF=("${CF[@]}" -include "$PORT_CFG_H")
if [[ "${UNITY_PORT_ENABLE_TEST_ACTIONS:-0}" == "1" ]]; then
  LAUNCHER_CF+=(-DUNITY_PORT_ENABLE_TEST_ACTIONS=1)
fi
clang "${LAUNCHER_CF[@]}" -fobjc-arc \
  -o "$O/$EXEC_NAME" "$SHARED_ROOT/core/launcher.m" \
  "$V/UnityPlayer.app/Contents/Frameworks/UnityPlayer.dylib" \
  -framework AppKit

# 4. Managed bootstrap & runtime assembly: UnityPortRuntime.dll
MCS_REFS=(
  -r:"$V/unityjit-macos/mscorlib.dll"
  -r:"$V/unityjit-macos/System.dll"
  -r:"$V/unityjit-macos/System.Core.dll"
  -r:"$V/Managed/UnityEngine.CoreModule.dll"
  -r:"$V/Managed/UnityEngine.AssetBundleModule.dll"
  -r:"$V/Managed/UnityEngine.AudioModule.dll"
  -r:"$V/Managed/UnityEngine.IMGUIModule.dll"
  -r:"$V/Managed/UnityEngine.InputLegacyModule.dll"
  -r:"$V/Managed/UnityEngine.UIModule.dll"
  -r:"$V/Managed/UnityEngine.TextRenderingModule.dll"
)

PD_MANAGED=""
if [[ -n "${PLAYER_DATA_DIR:-}" && -d "$PLAYER_DATA_DIR/Managed" ]]; then
  PD_MANAGED="$PLAYER_DATA_DIR/Managed"
fi

if [[ -n "$PD_MANAGED" && -f "$PD_MANAGED/UnityEngine.UI.dll" ]]; then
  MCS_REFS+=(-r:"$PD_MANAGED/UnityEngine.UI.dll")
elif [[ -f "$GAME_MANAGED/UnityEngine.UI.dll" ]]; then
  MCS_REFS+=(-r:"$GAME_MANAGED/UnityEngine.UI.dll")
elif [[ -f "$V/Managed/UnityEngine.UI.dll" ]]; then
  MCS_REFS+=(-r:"$V/Managed/UnityEngine.UI.dll")
fi

MCS_DEFINES=()
if [[ -n "$PD_MANAGED" && -f "$PD_MANAGED/Unity.TextMeshPro.dll" ]]; then
  MCS_REFS+=(-r:"$PD_MANAGED/Unity.TextMeshPro.dll")
  MCS_DEFINES+=(-d:HAS_TMP)
elif [[ -f "$GAME_MANAGED/Unity.TextMeshPro.dll" ]]; then
  MCS_REFS+=(-r:"$GAME_MANAGED/Unity.TextMeshPro.dll")
  MCS_DEFINES+=(-d:HAS_TMP)
elif [[ -f "$V/Managed/Unity.TextMeshPro.dll" ]]; then
  MCS_REFS+=(-r:"$V/Managed/Unity.TextMeshPro.dll")
  MCS_DEFINES+=(-d:HAS_TMP)
fi

"$MCS" -nologo -target:library -optimize+ -warnaserror+ -nostdlib \
  -out:"$O/UnityPortRuntime.dll" \
  "${MCS_DEFINES[@]}" \
  "${MCS_REFS[@]}" \
  "${CS_SRCS[@]}"

echo "[build_native] built $EXEC_NAME, libunitymac.dylib, UnityPortRuntime.dll (profile=$PORT_PROFILE)"
otool -L "$O/libunitymac.dylib" "$O/$EXEC_NAME" | grep -v ':$'
