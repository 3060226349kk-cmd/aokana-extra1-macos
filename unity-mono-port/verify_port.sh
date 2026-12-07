#!/bin/zsh
# Static & optional zero-interference offscreen cold-boot smoke verifier for Unity (Mono) macOS ports.
# Usage: verify_port.sh [--port-env path/to/port.env] [--app path/to/App.app] [--smoke]
set -euo pipefail

SHARED_ROOT="${0:A:h}"
source "$SHARED_ROOT/lib_port_env.zsh"

RUN_SMOKE=0
APP_OVERRIDE=""
while (( $# > 0 )); do
  case "$1" in
    --smoke) RUN_SMOKE=1; shift ;;
    --app) APP_OVERRIDE="${2:-}"; shift 2 ;;
    *) shift ;;
  esac
done

if [[ -n "$APP_OVERRIDE" ]]; then
  APP_BUNDLE="$APP_OVERRIDE"
elif [[ -z "${APP_BUNDLE:-}" ]]; then
  if [[ -n "${OUT:-}" && -d "$OUT" ]]; then
    APP_BUNDLE="$OUT"
  elif [[ -d "$PROJ_DIR/out/$APP_NAME.app" ]]; then
    APP_BUNDLE="$PROJ_DIR/out/$APP_NAME.app"
  else
    typeset -a built_apps
    built_apps=("$PROJ_DIR"/build/out/*/"$APP_NAME.app"(N/On))
    if (( ${#built_apps} > 0 )); then
      APP_BUNDLE="${built_apps[1]}"
    else
      APP_BUNDLE="$HOME/Applications/$APP_NAME.app"
    fi
  fi
fi

[[ -d "$APP_BUNDLE" ]] || { echo "ERROR: app bundle not found: $APP_BUNDLE (pass --app /path/to/App.app)" >&2; exit 1; }
APP_SUPPORT="$HOME/Library/Application Support/$SUPPORT_DIR"

PROBE="$HOME/.agents/skills/verifying-game-ports/scripts/probe_macos_port.sh"
if [[ -f "$PROBE" ]]; then
  bash "$PROBE" "$APP_BUNDLE" "$GAME" "$APP_SUPPORT"
fi

mkdir -p "$PROJ_DIR/build/qa"
python3 -I "$SHARED_ROOT/tools/qa_static_audit.py" \
  --port-env "$PORT_ENV" \
  --app "$APP_BUNDLE" \
  --game "$GAME" \
  --project "$PROJ_DIR" \
  --support "$APP_SUPPORT" \
  --include-mutation-check \
  --out "$PROJ_DIR/build/qa/static_audit.json"

if (( RUN_SMOKE == 1 )); then
  if pgrep -x "$EXEC_NAME" >/dev/null 2>&1; then
    echo "ERROR: $EXEC_NAME is currently running; refusing automated smoke launch" >&2
    exit 1
  fi
  WORK_SMOKE="$(mktemp -d "${TMPDIR:-/tmp}/umac-smoke.XXXXXX")"
  SMOKE_APP="$WORK_SMOKE/$APP_NAME.app"
  SMOKE_BUNDLE_ID="${BUNDLE_ID}.smoke"
  DEF_BACKUP="$WORK_SMOKE/defaults_before.plist"
  HAD_DEFAULTS=0
  if defaults export "$BUNDLE_ID" "$DEF_BACKUP" >/dev/null 2>&1 && [[ -s "$DEF_BACKUP" ]]; then
    HAD_DEFAULTS=1
  fi
  cleanup_smoke() {
    if [[ -d "$SMOKE_APP" ]]; then
      /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
        -u "$SMOKE_APP" >/dev/null 2>&1 || true
    fi
    defaults delete "$SMOKE_BUNDLE_ID" >/dev/null 2>&1 || true
    if (( HAD_DEFAULTS == 1 )) && [[ -f "$DEF_BACKUP" ]]; then
      defaults import "$BUNDLE_ID" "$DEF_BACKUP" >/dev/null 2>&1 || true
    else
      defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK_SMOKE"
  }
  trap cleanup_smoke EXIT

  cp -cR "$APP_BUNDLE" "$SMOKE_APP" 2>/dev/null || cp -pR "$APP_BUNDLE" "$SMOKE_APP"
  /usr/libexec/PlistBuddy -c "Add :LSUIElement bool true" "$SMOKE_APP/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Set :LSUIElement true" "$SMOKE_APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $SMOKE_BUNDLE_ID" "$SMOKE_APP/Contents/Info.plist"
  codesign --force --deep --sign - "$SMOKE_APP" >/dev/null 2>&1

  ISO_HOME="$WORK_SMOKE/isolated_home"
  mkdir -p "$ISO_HOME"
  env "$HOME_ENV_VAR=$ISO_HOME" UNITY_PORT_QA_MODE=1 UNITY_PORT_MUTE=1 UNITY_PORT_GAME_DIR="$GAME" \
    "$SMOKE_APP/Contents/MacOS/$EXEC_NAME" -batchmode -mute >"$WORK_SMOKE/stdout.log" 2>&1 &
  SPID=$!
  sleep 12
  if kill -0 "$SPID" 2>/dev/null; then
    kill -TERM "$SPID"
  fi
  smoke_rc=0
  wait "$SPID" || smoke_rc=$?
  (( smoke_rc == 0 )) || { echo "ERROR: smoke run exited with non-zero code $smoke_rc" >&2; exit 1; }
  grep -q '\[UnityMac\] dataPath redirect:' "$ISO_HOME/Logs/Player.log" || {
    echo "ERROR: missing [UnityMac] dataPath redirect in Player.log" >&2
    exit 1
  }
  echo "[verify_port] offscreen silent cold-boot smoke PASSED (exit 0)"
fi
