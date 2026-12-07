#!/bin/zsh
# Assemble a native arm64 macOS .app bundle for a Unity (Mono) visual novel port.
# Game archives remain read-only in place and are mounted via narrowed symlinks at launch.
set -euo pipefail

SHARED_ROOT="${0:A:h}"
source "$SHARED_ROOT/lib_port_env.zsh"

B="$PROJ_DIR/build"
NB="$B/native"
GD="$GAME/$DATA_SUBDIR"
PD="${PLAYER_DATA_DIR:-$GD}"
OUT="${OUT:-$B/out/$(date +%Y%m%d-%H%M%S)/$APP_NAME.app}"

DATA_U3D_SRC="$GD/data.unity3d"
if [[ -f "$PD/data.unity3d" ]]; then
  DATA_U3D_SRC="$PD/data.unity3d"
fi
[[ -f "$DATA_U3D_SRC" ]] || { echo "ERROR: game data not found: $DATA_U3D_SRC (set GAME=/path/to/game)" >&2; exit 1; }
[[ "$DATA_U3D_SRC" != "$GD/data.unity3d" ]] && echo "[build_app] player data override: $DATA_U3D_SRC"

V="$(resolve_unity_runtime)" || {
  echo "ERROR: Unity $UNITY_VERSION runtime missing (run stage_unity_runtime.sh or set UNITY_RUNTIME_DIR)" >&2
  exit 1
}

if [[ -z "${METAL_SHADERS:-}" ]]; then
  typeset -a ms
  ms=()
  if [[ -n "${METAL_PLAYER_DIR:-}" && -d "$METAL_PLAYER_DIR" ]]; then
    ms=("$METAL_PLAYER_DIR"/*/MetalShaders.app(N/On))
  fi
  if (( ${#ms} == 0 )); then
    ms=("$B"/metal_player/*/MetalShaders.app(N/On))
  fi
  if (( ${#ms} > 0 )); then
    METAL_SHADERS="${ms[1]}"
  elif [[ "${ALLOW_NO_METAL_SHADERS:-0}" != "1" ]]; then
    echo "ERROR: no Metal shader build found under ${METAL_PLAYER_DIR:-$B/metal_player} (run build_shaders.sh or set METAL_SHADERS)" >&2
    exit 1
  fi
fi
[[ -n "${METAL_SHADERS:-}" ]] && echo "[build_app] Metal shaders: $METAL_SHADERS"

# Refuse to clobber a running target binary at $OUT
if [[ -e "$OUT" ]] && pgrep -f "$OUT/Contents/MacOS/$EXEC_NAME" >/dev/null 2>&1; then
  echo "ERROR: $OUT is currently running; refusing to overwrite" >&2
  exit 1
fi

# Always rebuild native & managed runtime components from current source + port.env
PORT_ENV="$PORT_ENV" PROJ_DIR="$PROJ_DIR" GAME="$GAME" UNITY_RUNTIME_DIR="$V" "$SHARED_ROOT/build_native.sh"

# Extract or stage AppIcon.icns
if [[ ! -f "$B/icon/AppIcon.icns" ]]; then
  if [[ -n "${GAME_EXE:-}" && -f "$GAME/$GAME_EXE" ]]; then
    python3 -I "$SHARED_ROOT/tools/extract_exe_icon.py" "$GAME/$GAME_EXE" "$B/icon/AppIcon.icns" ${ICON_FALLBACK:+"$ICON_FALLBACK"}
  elif [[ -n "${ICON_FALLBACK:-}" && -f "$ICON_FALLBACK" ]]; then
    mkdir -p "$B/icon"
    if [[ "${ICON_FALLBACK:e:l}" == "icns" ]]; then
      cp -f "$ICON_FALLBACK" "$B/icon/AppIcon.icns"
    else
      python3 -I "$SHARED_ROOT/tools/extract_exe_icon.py" "" "$B/icon/AppIcon.icns" "$ICON_FALLBACK"
    fi
  fi
fi

mkdir -p "${OUT:h}"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/$APP_NAME.app"
C="$APP/Contents"
RD="$C/Resources/Data"
mkdir -p "$C/MacOS" "$C/Frameworks" "$RD/Managed" "$C/Resources/zh-Hans.lproj"

# 1. Engine & native frameworks
cp "$NB/$EXEC_NAME" "$C/MacOS/"
cp "$V/UnityPlayer.app/Contents/Frameworks/"*.dylib "$NB/libunitymac.dylib" "$C/Frameworks/"
HAS_STEAM=0
if [[ -f "$NB/libsteam_api.dylib" ]]; then
  cp "$NB/libsteam_api.dylib" "$C/Frameworks/"
  HAS_STEAM=1
fi
cp "$V/UnityPlayer.app/Contents/Resources/unity default resources" "$C/Resources/"
cp -R "$V/MacPlayerEntryPoint/Resources/MainMenu.nib" "$C/Resources/"
[[ -f "$B/icon/AppIcon.icns" ]] && cp "$B/icon/AppIcon.icns" "$C/Resources/"
cp -R "$V/MonoBleedingEdge" "$C/MonoBleedingEdge"

PORT_PROFILE="$PORT_PROFILE" HAS_STEAM="$HAS_STEAM" \
python3 -I - "$C/MonoBleedingEdge/etc/mono/config" <<'PY'
import os, re, sys

p = sys.argv[1]
s = open(p, encoding="utf-8").read()
lib = "@executable_path/../Frameworks/libunitymac.dylib"
profile = os.environ.get("PORT_PROFILE", "generic")
has_steam = os.environ.get("HAS_STEAM") == "1"

s = re.sub(
    r'(<dllmap dll="(?:gdiplus|gdiplus\.dll|gdi32|gdi32\.dll)" target=")[^"]*(")',
    r"\g<1>" + lib + r"\g<2>",
    s,
)
s = s.replace(
    '<dllentry dll="__Internal" name="CopyMemory"',
    f'<dllentry dll="{lib}" name="GetUserDefaultUILanguage" target="GetUserDefaultUILanguage"/>\n\t\t<dllentry dll="__Internal" name="CopyMemory"',
    1,
)

extra = [
    f'\t<dllmap dll="unitymac" target="{lib}"/>',
    f'\t<dllmap dll="i:user32.dll" target="{lib}"/>',
    f'\t<dllmap dll="i:comdlg32.dll" target="{lib}"/>',
]
if profile == "aokana_sprite":
    extra.append(f'\t<dllmap dll="aokanaproc" target="{lib}"/>')
if has_steam:
    steam_lib = "@executable_path/../Frameworks/libsteam_api.dylib"
    extra.extend([
        f'\t<dllmap dll="steam_api" target="{steam_lib}"/>',
        f'\t<dllmap dll="steam_api64" target="{steam_lib}"/>',
        f'\t<dllmap dll="sdkencryptedappticket" target="{steam_lib}"/>',
        f'\t<dllmap dll="sdkencryptedappticket64" target="{steam_lib}"/>',
    ])

s = s.replace("</configuration>", "\n".join(extra) + "\n</configuration>")
open(p, "w", encoding="utf-8").write(s)
PY

# 2. Player data: Metal-patched data.unity3d + optional Metal-patched font bundle + small runtime files
if [[ -n "${METAL_SHADERS:-}" ]]; then
  python3 -I "$SHARED_ROOT/tools/patch_data.py" "$DATA_U3D_SRC" "$RD/data.unity3d" "$METAL_SHADERS"
else
  python3 -I "$SHARED_ROOT/tools/patch_data.py" "$DATA_U3D_SRC" "$RD/data.unity3d"
fi

if [[ -n "${FONT_BUNDLE_REL:-}" ]]; then
  FONT_SRC=""
  if [[ -f "$PD/$FONT_BUNDLE_REL" ]]; then
    FONT_SRC="$PD/$FONT_BUNDLE_REL"
  elif [[ -f "$GD/$FONT_BUNDLE_REL" ]]; then
    FONT_SRC="$GD/$FONT_BUNDLE_REL"
  fi
  if [[ -n "$FONT_SRC" ]]; then
    mkdir -p "${RD}/${FONT_BUNDLE_REL:h}"
    python3 -I "$SHARED_ROOT/tools/patch_font.py" "$FONT_SRC" "$RD/$FONT_BUNDLE_REL" "$METAL_SHADERS"
  fi
fi

for small in sharedassets0.resource boot.config app.info; do
  if [[ -f "$PD/$small" ]]; then
    cp "$PD/$small" "$RD/"
  elif [[ -f "$GD/$small" ]]; then
    cp "$GD/$small" "$RD/"
  fi
done

typeset -a ress_files
if [[ "$DATA_U3D_SRC" == "$PD/data.unity3d" ]]; then
  ress_files=("$PD"/*.resS(N))
else
  ress_files=("$GD"/*.resS(N))
fi
for rf in "${ress_files[@]}"; do
  [[ -f "$rf" ]] && cp "$rf" "$RD/"
done

for f in "$GD"/Managed/*.dll(N); do
  b="${f:t}"
  if [[ -f "$V/Managed/$b" ]]; then
    cp "$V/Managed/$b" "$RD/Managed/"
  elif [[ -f "$V/unityjit-macos/$b" ]]; then
    cp "$V/unityjit-macos/$b" "$RD/Managed/"
  elif [[ "$PD" != "$GD" && -f "$PD/Managed/$b" ]]; then
    cp "$PD/Managed/$b" "$RD/Managed/"
  else
    cp "$f" "$RD/Managed/"
  fi
done
if [[ "$PD" != "$GD" ]]; then
  if [[ -d "$PD/Managed" ]]; then
    for f in "$PD"/Managed/*.dll(N); do
      b="${f:t}"
      [[ -f "$RD/Managed/$b" ]] && continue
      if [[ -f "$V/Managed/$b" ]]; then
        cp "$V/Managed/$b" "$RD/Managed/"
      elif [[ -f "$V/unityjit-macos/$b" ]]; then
        cp "$V/unityjit-macos/$b" "$RD/Managed/"
      else
        cp "$f" "$RD/Managed/"
      fi
    done
  fi
  for f in "$V"/Managed/UnityEngine*.dll(N); do
    b="${f:t}"
    [[ -f "$RD/Managed/$b" ]] || cp "$f" "$RD/Managed/"
  done
fi
cp "$NB/UnityPortRuntime.dll" "$RD/Managed/"

SA_IN="$GD/ScriptingAssemblies.json"
[[ -f "$PD/ScriptingAssemblies.json" ]] && SA_IN="$PD/ScriptingAssemblies.json"
RI_IN="$GD/RuntimeInitializeOnLoads.json"
[[ -f "$PD/RuntimeInitializeOnLoads.json" ]] && RI_IN="$PD/RuntimeInitializeOnLoads.json"

python3 -I - "$SA_IN" "$RD/ScriptingAssemblies.json" \
  "$RI_IN" "$RD/RuntimeInitializeOnLoads.json" "$RD/Managed" <<'PY'
import json, os, sys

sa_in, sa_out, ri_in, ri_out, rd_managed = sys.argv[1:6]
if os.path.isfile(sa_in):
    sa = json.load(open(sa_in, encoding="utf-8"))
else:
    sa = {"names": [], "types": []}
names = sa.setdefault("names", [])
types = sa.setdefault("types", [])

if os.path.isdir(rd_managed):
    if not names:
        for fn in sorted(os.listdir(rd_managed)):
            if fn.endswith(".dll") and (fn == "UnityEngine.dll" or (fn.startswith("UnityEngine.") and fn != "UnityEngine.UI.dll")):
                names.append(fn)
                types.append(2)
    else:
        for fn in sorted(os.listdir(rd_managed)):
            if fn.endswith(".dll") and fn.startswith("UnityEngine.") and fn.endswith("Module.dll") and fn not in names:
                names.append(fn)
                types.append(2)
    for req in (
        "Assembly-CSharp-firstpass.dll",
        "Assembly-CSharp.dll",
        "Unity.TextMeshPro.dll",
        "UnityEngine.UI.dll",
        "NVorbis.dll",
        "UnityPortRuntime.dll",
    ):
        if os.path.isfile(os.path.join(rd_managed, req)) and req not in names:
            names.append(req)
            types.append(16)
elif "UnityPortRuntime.dll" not in names:
    names.append("UnityPortRuntime.dll")
    types.append(16)
json.dump(sa, open(sa_out, "w", encoding="utf-8"), separators=(",", ":"))

existing_root = []
if os.path.isfile(ri_in):
    try:
        existing_root = json.load(open(ri_in, encoding="utf-8")).get("root", [])
    except Exception:
        existing_root = []
existing_root = [e for e in existing_root if e.get("assemblyName") != "UnityPortRuntime"]

entry = lambda m, t: {
    "assemblyName": "UnityPortRuntime",
    "nameSpace": "",
    "className": "UnityMacBootstrap",
    "methodName": m,
    "loadTypes": t,
    "isUnityClass": False,
}
root = [entry("Init", 4), entry("BeforeSceneLoad", 1)] + existing_root + [entry("Start", 0)]
json.dump({"root": root}, open(ri_out, "w", encoding="utf-8"), separators=(",", ":"))
PY

# 3. Info.plist & Simplified Chinese InfoPlist.strings
HAS_ICON=0
[[ -f "$C/Resources/AppIcon.icns" ]] && HAS_ICON=1

APP_NAME="$APP_NAME" EXEC_NAME="$EXEC_NAME" BUNDLE_ID="$BUNDLE_ID" \
APP_VERSION="$APP_VERSION" APP_BUILD="$APP_BUILD" APP_CATEGORY="${APP_CATEGORY:-public.app-category.adventure-games}" \
COPYRIGHT_TEXT="${COPYRIGHT_TEXT:-}" \
HAS_ICON="$HAS_ICON" \
python3 -I - "$C/Info.plist" "$C/Resources/zh-Hans.lproj/InfoPlist.strings" <<'PY'
import os, plistlib, sys

plist_out, strings_out = sys.argv[1:3]
name = os.environ["APP_NAME"]
plist_obj = {
    "CFBundleDevelopmentRegion": "zh_CN",
    "CFBundleLocalizations": ["zh_CN"],
    "CFBundleDisplayName": name,
    "CFBundleExecutable": os.environ["EXEC_NAME"],
    "CFBundleIdentifier": os.environ["BUNDLE_ID"],
    "CFBundleInfoDictionaryVersion": "6.0",
    "CFBundleName": name,
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": os.environ.get("APP_VERSION", "1.0"),
    "CFBundleVersion": os.environ.get("APP_BUILD", "1"),
    "CFBundleSupportedPlatforms": ["MacOSX"],
    "LSApplicationCategoryType": os.environ.get("APP_CATEGORY", "public.app-category.adventure-games"),
    "LSMinimumSystemVersion": "13.0",
    "NSHighResolutionCapable": True,
    "NSMainNibFile": "MainMenu",
    "NSPrincipalClass": "PlayerApplication",
    "NSHumanReadableCopyright": os.environ.get("COPYRIGHT_TEXT", ""),
}
if os.environ.get("HAS_ICON") == "1":
    plist_obj["CFBundleIconFile"] = "AppIcon"

with open(plist_out, "wb") as f:
    plistlib.dump(plist_obj, f, sort_keys=False)

esc = name.replace("\\", "\\\\").replace('"', '\\"')
with open(strings_out, "w", encoding="utf-8") as f:
    f.write(f'CFBundleName = "{esc}";\nCFBundleDisplayName = "{esc}";\n')
PY

# 4. Strip xattrs, sign dylibs individually, deep-sign bundle, and strictly verify BEFORE installing
xattr -cr "$APP"
codesign --force --sign - "$C/Frameworks/"*.dylib
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

if [[ -e "$OUT" ]]; then
  mkdir -p "$HOME/.Trash"
  TS="$(date +%Y%m%d-%H%M%S)"
  TRASH_DST="$HOME/.Trash/${OUT:t:r}-${TS}.${OUT:e}.old"
  while [[ -e "$TRASH_DST" ]]; do
    TS="${TS}_1"
    TRASH_DST="$HOME/.Trash/${OUT:t:r}-${TS}.${OUT:e}.old"
  done
  mv "$OUT" "$TRASH_DST"
  echo "[build_app] moved previous bundle to Trash (rename back to .app to roll back): $TRASH_DST"
fi
mv "$APP" "$OUT"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$OUT" >/dev/null 2>&1 || true
du -sh "$OUT" | cat
shasum -a 256 "$OUT/Contents/MacOS/$EXEC_NAME"
