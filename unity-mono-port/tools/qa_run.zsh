#!/bin/zsh
# Parameterized QA run of a built Unity (Mono) macOS .app with isolated saves, Metal HUD, GPU/CPU sampling, and screenshots.
# Usage: qa_run.zsh [--port-env path/to/port.env] <outdir> <App.app> <quit-second> [player/defaults args]
set -euo pipefail
zmodload zsh/datetime

T="${0:A:h}"
SHARED_ROOT="${T:h}"
if [[ "${1:-}" == "--port-env" && -n "${2:-}" ]]; then
  source "$SHARED_ROOT/lib_port_env.zsh" --port-env "$2"
  shift 2
elif [[ -f "${PORT_ENV:-$PWD/port.env}" ]]; then
  source "$SHARED_ROOT/lib_port_env.zsh"
fi

R="$1"; APP="$2"; QUIT="$3"; shift 3
EXEC_NAME="${EXEC_NAME:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist")}"
HOME_ENV_VAR="${HOME_ENV_VAR:-UNITY_PORT_HOME}"
SAVE_SUBDIR="${SAVE_SUBDIR:-SaveData}"

BIN_DIR="$R/.bin"
mkdir -p "$BIN_DIR" "$R/apphome/$SAVE_SUBDIR"
for x in winall screenlock; do
  [[ -x "$BIN_DIR/$x" ]] || swiftc -O "$T/$x.swift" -o "$BIN_DIR/$x"
done

"$BIN_DIR/screenlock" | grep -q 'screenLocked: 0' && "$BIN_DIR/screenlock" | grep -q 'displayAsleep: 0' \
  || { echo "screen locked or display asleep: Unity would stall" >&2; exit 1; }
pgrep -f "MacOS/$EXEC_NAME" > /dev/null && { echo "the game ($EXEC_NAME) is already running" >&2; exit 1; }

if [[ -n "${SUPPORT_DIR:-}" && -n "${GLOBAL_SAVE_FILES:-}" ]]; then
  FIRST_GLOBAL="${GLOBAL_SAVE_FILES%% *}"
  LIVE_SYS="$HOME/Library/Application Support/$SUPPORT_DIR/$SAVE_SUBDIR/$FIRST_GLOBAL"
  [[ -f "$LIVE_SYS" ]] && cp -p "$LIVE_SYS" "$R/apphome/$SAVE_SUBDIR/"
fi

SHOTS=(${=SHOTS:-12 22})
SAMPLE=(${=SAMPLE:-12 22})
cpu() { ps -o time= -p $1 | awk -F'[:.]' '{ if (NF==3) print $1*60+$2+$3/100; else print $1*3600+$2*60+$3+$4/100 }'; }
gamewin() { "$BIN_DIR/winall" $1 | awk '/layer=0/ { split($6, wh, "x"); a = wh[1]*wh[2]; if (a > best) { best = a; id = $1 } } END { sub("id=", "", id); print id }'; }

A="${ACTIONS:+$ACTIONS;}${QUIT}:terminate:"
env "$HOME_ENV_VAR=$R/apphome" UNITY_PORT_TEST_ACTIONS="$A" MTL_HUD_ENABLED=1 \
  "$APP/Contents/MacOS/$EXEC_NAME" "$@" > "$R/stdout.txt" 2>&1 &
pid=$!; start=$EPOCHREALTIME; echo "pid $pid actions $A"
typeset -A done; t0=
while kill -0 $pid 2>/dev/null; do
  el=$(( EPOCHREALTIME - start ))
  if [[ -z $t0 ]] && (( el >= SAMPLE[1] )); then g0=$(python3 -I "$T/gpu_time.py" $pid); c0=$(cpu $pid); t0=$EPOCHREALTIME; fi
  if [[ -n $t0 && -z ${done[s]:-} ]] && (( el >= SAMPLE[2] )); then
    done[s]=1; g1=$(python3 -I "$T/gpu_time.py" $pid); c1=$(cpu $pid); t1=$EPOCHREALTIME
    python3 -c "import sys; g0,g1,c0,c1,t0,t1=map(float,sys.argv[1:]); dt=t1-t0; print(f'GPU busy {100*(g1-g0)/1e9/dt:.1f}%  CPU {100*(c1-c0)/dt:.1f}%  over {dt:.1f}s')" $g0 $g1 $c0 $c1 $t0 $t1
  fi
  for s in $SHOTS; do
    if [[ -z ${done[$s]:-} ]] && (( el >= s )); then
      done[$s]=1; wid=$(gamewin $pid); "$BIN_DIR/winall" $pid | awk -v w="id=$wid" '$1 == w' | sed "s/^/t=$s /"
      [[ -n $wid ]] && screencapture -x -o -l $wid "$R/shot$s.png"
      [[ " ${MENUSHOT:-} " == *" $s "* ]] && screencapture -x -R0,0,1728,40 "$R/menubar$s.png"
    fi
  done
  (( el > QUIT + 15 )) && { echo "no exit 15 s after terminate:, sending SIGTERM"; kill -TERM $pid; sleep 2; kill -9 $pid 2>/dev/null || true; break; }
  sleep 0.25
done
rc=0
wait $pid 2>/dev/null || rc=$?
echo "exit code $rc after $(printf %.1f $(( EPOCHREALTIME - start ))) s"
grep -E '\[UnityMac\]|\[AokanaSprite\]|RecreateSurface|Exception' "$R/apphome/Logs/Player.log" | head -40 || true
