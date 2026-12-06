#!/bin/zsh
# Stage macOS arm64 Mono runtime pieces into <project>/vendor/unity-<UNITY_VERSION>.
# Priority:
#   1. Explicit UNITY_RUNTIME_DIR (or $1 if pointing to an already-staged runtime dir) via APFS cp -cR
#   2. Shared cache ~/Projects/Gal/_shared/cache/unity/<UNITY_VERSION> via APFS cp -cR
#   3. Installed Unity Editor (/Applications/Unity/Hub/Editor/<UNITY_VERSION>/Unity.app or $1)
set -euo pipefail

SHARED_ROOT="${0:A:h}"
if [[ -f "${PORT_ENV:-$PWD/port.env}" || "${1:-}" == "--port-env" ]]; then
  source "$SHARED_ROOT/lib_port_env.zsh"
else
  PROJ_DIR="${PROJ_DIR:-$PWD}"
  UNITY_VERSION="${UNITY_VERSION:-2021.3.15f1}"
  UNITY_CHANGESET="${UNITY_CHANGESET:-e8e88683f834}"
fi

DEST="${STAGE_DEST:-$PROJ_DIR/vendor/unity-$UNITY_VERSION}"
ARG_SRC="${1:-}"
CACHE_DIR="$HOME/Projects/Gal/_shared/cache/unity/$UNITY_VERSION"
SHA_LIST="$SHARED_ROOT/tools/unity_runtime.sha256"

is_staged_runtime() {
  local d="$1"
  [[ -n "$d" && -f "$d/UnityPlayer.app/Contents/Frameworks/UnityPlayer.dylib" && -f "$d/unityjit-macos/mscorlib.dll" ]]
}

clone_tree() {
  local src="$1" dst="$2"
  rm -rf "$dst"
  mkdir -p "${dst:h}"
  cp -cR "$src" "$dst" 2>/dev/null || cp -pR "$src" "$dst"
}

if is_staged_runtime "$DEST"; then
  echo "[stage_unity_runtime] already staged: $DEST"
  exit 0
fi

for cand in "${UNITY_RUNTIME_DIR:-}" "$ARG_SRC" "$CACHE_DIR"; do
  if is_staged_runtime "$cand"; then
    clone_tree "$cand" "$DEST"
    if [[ "$UNITY_VERSION" == "2021.3.15f1" && -f "$SHA_LIST" ]]; then
      ( cd "$DEST" && shasum -a 256 -c --quiet "$SHA_LIST" )
    fi
    echo "[stage_unity_runtime] cloned Unity $UNITY_VERSION runtime from $cand -> $DEST"
    exit 0
  fi
done

EDITOR_APP="${ARG_SRC:-${UNITY_APP:-/Applications/Unity/Hub/Editor/$UNITY_VERSION/Unity.app}}"
C="$EDITOR_APP/Contents"
M="$C/PlaybackEngines/MacStandaloneSupport"
[[ -d "$M/Variations/macos_arm64_player_nondevelopment_mono/UnityPlayer.app" ]] || {
  echo "ERROR: Unity $UNITY_VERSION (Apple Silicon) not found at $EDITOR_APP and no cached runtime available" >&2
  exit 1
}

typeset -A SRC
SRC=(
  UnityPlayer.app     "$M/Variations/macos_arm64_player_nondevelopment_mono/UnityPlayer.app"
  Managed             "$M/Variations/mono/Managed"
  MacPlayerEntryPoint "$M/Source/Player/MacPlayer/MacPlayerEntryPoint"
  MonoBleedingEdge    "$M/MonoBleedingEdge"
  unityjit-macos      "$C/MonoBleedingEdge/lib/mono/unityjit-macos"
)

rm -rf "$DEST"
mkdir -p "$DEST"

if [[ "$UNITY_VERSION" == "2021.3.15f1" && -f "$SHA_LIST" ]]; then
  missing=0; n=0
  while IFS= read -r line; do
    rel="${line#*  }"; top="${rel%%/*}"; src="${SRC[$top]:-}/${rel#*/}"
    if [[ -z "${SRC[$top]:-}" || ! -f "$src" ]]; then
      echo "missing in editor: $src" >&2
      missing=$((missing + 1))
      continue
    fi
    mkdir -p "$DEST/${rel:h}"
    cp -p "$src" "$DEST/$rel"
    n=$((n + 1))
  done < "$SHA_LIST"
  (( missing == 0 )) || { echo "ERROR: $missing file(s) missing from Unity $UNITY_VERSION ($UNITY_CHANGESET)" >&2; exit 1; }
  ( cd "$DEST" && shasum -a 256 -c --quiet "$SHA_LIST" )
  echo "[stage_unity_runtime] staged $n verified files into $DEST"
else
  for top src_dir in "${(@kv)SRC}"; do
    cp -cR "$src_dir" "$DEST/$top" 2>/dev/null || cp -pR "$src_dir" "$DEST/$top"
  done
  echo "[stage_unity_runtime] staged Unity $UNITY_VERSION runtime into $DEST"
fi

if [[ "${POPULATE_UNITY_CACHE:-0}" == "1" && ! -d "$CACHE_DIR" ]]; then
  clone_tree "$DEST" "$CACHE_DIR"
fi
