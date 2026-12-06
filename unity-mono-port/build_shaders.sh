#!/bin/zsh
# Compile every shader the game uses for Metal: optionally regenerate custom Vulkan shaders via spirv-cross,
# then let Unity <UNITY_VERSION> build a minimal Metal-only macOS player with all shaders always-included.
set -euo pipefail

SHARED_ROOT="${0:A:h}"
source "$SHARED_ROOT/lib_port_env.zsh"

B="$PROJ_DIR/build"
SH="$B/shaders"
PROJ="$B/shaderproj"
U="${UNITY:-/Applications/Unity/Hub/Editor/$UNITY_VERSION/Unity.app/Contents/MacOS/Unity}"
GD="$GAME/$DATA_SUBDIR"

[[ -f "$GD/data.unity3d" ]] || { echo "ERROR: game data not found: $GD/data.unity3d (set GAME=/path/to/game)" >&2; exit 1; }
[[ -x "$U" ]] || { echo "ERROR: Unity $UNITY_VERSION editor not found: $U" >&2; exit 1; }

mkdir -p "$SH" "$B/logs" "$B/bin"
export SMOLV_DECODE_BIN="$B/bin/smolv_decode"

INV_INPUTS=("$GD/data.unity3d")
if [[ -n "${FONT_BUNDLE_REL:-}" && -f "$GD/$FONT_BUNDLE_REL" ]]; then
  INV_INPUTS+=("$GD/$FONT_BUNDLE_REL")
fi

python3 -I "$SHARED_ROOT/tools/shader_inventory.py" "${INV_INPUTS[@]}" --json "$SH/inventory.json" >/dev/null
python3 -I -c "import json,sys; n=sorted({r['name'] for r in json.load(open(sys.argv[1]))}); open(sys.argv[2],'w').write('\n'.join(n)+'\n')" \
  "$SH/inventory.json" "$SH/names.txt"

rm -rf "$PROJ/Assets/GameShaders"
mkdir -p "$PROJ/Assets/Editor" "$PROJ/Assets/GameShaders" "$PROJ/Packages"
cp "$SHARED_ROOT/tools/unity/MetalShaderBuild.cs" "$PROJ/Assets/Editor/"

if [[ -n "${CUSTOM_SHADER_REGEX:-}" ]]; then
  command -v spirv-cross >/dev/null || { echo "ERROR: spirv-cross not found (brew install spirv-cross)" >&2; exit 1; }
  SMOLV_OUT="$SMOLV_DECODE_BIN" SMOLV_SRC_DIR="$B/src/smolv" "$SHARED_ROOT/tools/build_smolv_decode.sh"
  python3 -I "$SHARED_ROOT/tools/gen_custom_shaders.py" "$GD/data.unity3d" "$PROJ/Assets/GameShaders" "$CUSTOM_SHADER_REGEX"
fi

if grep -q '^TextMeshPro/' "$SH/names.txt" && [[ ! -d "$PROJ/Assets/TextMesh Pro/Shaders" ]]; then
  TMP_SHA=1ce172027b906a30be33cefe7b2ee46e1c8d35f729359b8b9785fc120d57b637
  TMP_TGZ="${U:h:h}/Resources/PackageManager/Editor/com.unity.textmeshpro-3.0.6.tgz"
  if ! echo "$TMP_SHA  $TMP_TGZ" | shasum -a 256 -c - >/dev/null 2>&1; then
    TMP_TGZ="$B/src/com.unity.textmeshpro-3.0.6.tgz"; mkdir -p "${TMP_TGZ:h}"
    [[ -f "$TMP_TGZ" ]] || curl -sSfL -o "$TMP_TGZ" https://download.packages.unity.com/com.unity.textmeshpro/-/com.unity.textmeshpro-3.0.6.tgz
    echo "$TMP_SHA  $TMP_TGZ" | shasum -a 256 -c - >/dev/null || { echo "CHECKSUM MISMATCH: $TMP_TGZ" >&2; exit 1; }
  fi
  python3 -I "$SHARED_ROOT/tools/unitypackage_extract.py" "$TMP_TGZ" \
    "package/Package Resources/TMP Essential Resources.unitypackage" "$PROJ" "Assets/TextMesh Pro/Shaders/"
fi

[[ -f "$PROJ/Packages/manifest.json" ]] || cat > "$PROJ/Packages/manifest.json" <<'JSON'
{
  "dependencies": {
    "com.unity.textmeshpro": "3.0.6",
    "com.unity.ugui": "1.0.0",
    "com.unity.modules.ai": "1.0.0",
    "com.unity.modules.androidjni": "1.0.0",
    "com.unity.modules.animation": "1.0.0",
    "com.unity.modules.assetbundle": "1.0.0",
    "com.unity.modules.audio": "1.0.0",
    "com.unity.modules.cloth": "1.0.0",
    "com.unity.modules.director": "1.0.0",
    "com.unity.modules.imageconversion": "1.0.0",
    "com.unity.modules.imgui": "1.0.0",
    "com.unity.modules.jsonserialize": "1.0.0",
    "com.unity.modules.particlesystem": "1.0.0",
    "com.unity.modules.physics": "1.0.0",
    "com.unity.modules.physics2d": "1.0.0",
    "com.unity.modules.screencapture": "1.0.0",
    "com.unity.modules.terrain": "1.0.0",
    "com.unity.modules.terrainphysics": "1.0.0",
    "com.unity.modules.tilemap": "1.0.0",
    "com.unity.modules.ui": "1.0.0",
    "com.unity.modules.uielements": "1.0.0",
    "com.unity.modules.umbra": "1.0.0",
    "com.unity.modules.unityanalytics": "1.0.0",
    "com.unity.modules.unitywebrequest": "1.0.0",
    "com.unity.modules.unitywebrequestassetbundle": "1.0.0",
    "com.unity.modules.unitywebrequestaudio": "1.0.0",
    "com.unity.modules.unitywebrequesttexture": "1.0.0",
    "com.unity.modules.unitywebrequestwww": "1.0.0",
    "com.unity.modules.vehicles": "1.0.0",
    "com.unity.modules.video": "1.0.0",
    "com.unity.modules.vr": "1.0.0",
    "com.unity.modules.wind": "1.0.0",
    "com.unity.modules.xr": "1.0.0"
  }
}
JSON

SHADER_OUT="$B/metal_player/$(date +%Y%m%d-%H%M%S)/MetalShaders.app"
mkdir -p "${SHADER_OUT:h}"
unity_rc=0
"$U" -batchmode -nographics -quit -projectPath "$PROJ" -executeMethod MetalShaderBuild.Build \
  -shaderList "$SH/names.txt" -out "$SHADER_OUT" -logFile "$B/logs/metal-build.log" || unity_rc=$?
grep -E '\[MetalShaderBuild\]|Shader error|error:' "$B/logs/metal-build.log" | head -40 || true
if (( unity_rc != 0 )); then
  echo "ERROR: Unity shader build failed (exit $unity_rc): see $B/logs/metal-build.log" >&2
  exit "$unity_rc"
fi
[[ -d "$SHADER_OUT" ]] || { echo "ERROR: no player built: see $B/logs/metal-build.log" >&2; exit 1; }
echo "PLAYER: $SHADER_OUT"
