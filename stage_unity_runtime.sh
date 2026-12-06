#!/bin/zsh
set -euo pipefail
PROJ_DIR="${0:A:h}"
export PORT_ENV="${PORT_ENV:-$PROJ_DIR/port.env}" PROJ_DIR
exec "$PROJ_DIR/unity-mono-port/stage_unity_runtime.sh" "$@"
