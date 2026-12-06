#!/bin/zsh
# Scaffold a lightweight Unity (Mono) macOS port project that delegates to ~/Projects/Gal/_shared/unity-mono-port.
# Usage: new_port.sh <target_project_dir> [generic|aokana_sprite]
set -euo pipefail

SHARED_ROOT="${0:A:h}"
TARGET_DIR="${1:-}"
PROFILE="${2:-generic}"

if [[ -z "$TARGET_DIR" ]]; then
  echo "Usage: $0 <target_project_dir> [generic|aokana_sprite]" >&2
  exit 2
fi

if [[ "$PROFILE" != "generic" && "$PROFILE" != "aokana_sprite" ]]; then
  echo "ERROR: unsupported profile '$PROFILE' (expected: generic | aokana_sprite)" >&2
  exit 2
fi

mkdir -p "$TARGET_DIR"
TARGET_DIR="${TARGET_DIR:A}"

if [[ ! -f "$TARGET_DIR/port.env" ]]; then
  python3 -I - "$SHARED_ROOT/port.env.example" "$TARGET_DIR/port.env" "$PROFILE" <<'PY'
import re, sys
src, dst, prof = sys.argv[1:4]
text = open(src, encoding="utf-8").read()
text = re.sub(r'^PORT_PROFILE="[^"]*"', f'PORT_PROFILE="{prof}"', text, flags=re.M)
open(dst, "w", encoding="utf-8").write(text)
PY
fi

for script in stage_unity_runtime.sh build_native.sh build_shaders.sh build_app.sh verify_port.sh; do
  cat > "$TARGET_DIR/$script" <<SH
#!/bin/zsh
set -euo pipefail
PROJ_DIR="\${0:A:h}"
export PORT_ENV="\${PORT_ENV:-\$PROJ_DIR/port.env}" PROJ_DIR
exec "$SHARED_ROOT/$script" "\$@"
SH
  chmod +x "$TARGET_DIR/$script"
done

echo "[new_port] initialized $TARGET_DIR (PORT_PROFILE=$PROFILE)"
