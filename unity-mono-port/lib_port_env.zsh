#!/bin/zsh
# Shared configuration & path-resolution helper sourced by unity-mono-port scripts.

SHARED_ROOT="${SHARED_ROOT:-${0:A:h}}"

# Parse optional leading --port-env <path>
if [[ "${1:-}" == "--port-env" && -n "${2:-}" ]]; then
  PORT_ENV="$2"
  shift 2
fi

if [[ -z "${PORT_ENV:-}" ]]; then
  if [[ -f "$PWD/port.env" ]]; then
    PORT_ENV="$PWD/port.env"
  elif [[ -n "${PROJ_DIR:-}" && -f "$PROJ_DIR/port.env" ]]; then
    PORT_ENV="$PROJ_DIR/port.env"
  else
    echo "ERROR: port.env not found (run from a port project directory or set PORT_ENV=/path/to/port.env)" >&2
    exit 1
  fi
fi
PORT_ENV="${PORT_ENV:A}"
[[ -f "$PORT_ENV" ]] || { echo "ERROR: port.env does not exist: $PORT_ENV" >&2; exit 1; }
PROJ_DIR="${PROJ_DIR:-${PORT_ENV:h}}"
PROJ_DIR="${PROJ_DIR:A}"

# Snapshot explicit caller environment overrides before sourcing port.env
typeset -A _CALLER_OVERRIDES
for _k in APP_NAME EXEC_NAME BUNDLE_ID APP_VERSION APP_BUILD APP_CATEGORY COPYRIGHT_TEXT \
          UNITY_VERSION UNITY_CHANGESET GAME GAME_DIR GAME_DIR_DEFAULT DATA_SUBDIR PROBE_FILE \
          GAME_EXE ICON_FALLBACK SUPPORT_DIR SAVE_SUBDIR GLOBAL_SAVE_FILES \
          SLOT_SAVE_PREFIX CANONICAL_SLOT_PREFIX HOME_ENV_VAR FONT_BUNDLE_REL \
          MOUNT_EXTRA_FILES TITLE_BGM_NAME PLAYER_DATA_DIR CUSTOM_SHADER_REGEX PORT_PROFILE \
          UNITY_RUNTIME_DIR GAME_MANAGED DEPS_DIR DEPS_CACHE_DIR \
          METAL_SHADERS METAL_PLAYER_DIR OUT APP_BUNDLE; do
  if (( ${+_CALLER_OVERRIDES[$_k]} == 0 )) && [[ -n "${(P)_k+set}" ]]; then
    _CALLER_OVERRIDES[$_k]="${(P)_k}"
  fi
done

source "$PORT_ENV"

for _k _v in "${(@kv)_CALLER_OVERRIDES}"; do
  typeset -gx "$_k=$_v"
done
unset _CALLER_OVERRIDES _k _v

PORT_PROFILE="${PORT_PROFILE:-generic}"
APP_CATEGORY="${APP_CATEGORY:-public.app-category.adventure-games}"
UNITY_VERSION="${UNITY_VERSION:-2021.3.15f1}"
UNITY_CHANGESET="${UNITY_CHANGESET:-e8e88683f834}"
SAVE_SUBDIR="${SAVE_SUBDIR:-SaveData}"
HOME_ENV_VAR="${HOME_ENV_VAR:-UNITY_PORT_HOME}"
GAME="${GAME:-${GAME_DIR:-$GAME_DIR_DEFAULT}}"

resolve_unity_runtime() {
  local cand
  for cand in \
    "${UNITY_RUNTIME_DIR:-}" \
    "$PROJ_DIR/vendor/unity-$UNITY_VERSION" \
    "$HOME/Projects/Gal/_shared/cache/unity/$UNITY_VERSION"; do
    [[ -n "$cand" ]] || continue
    if [[ -f "$cand/UnityPlayer.app/Contents/Frameworks/UnityPlayer.dylib" && -f "$cand/unityjit-macos/mscorlib.dll" ]]; then
      echo "${cand:A}"
      return 0
    fi
  done
  return 1
}
