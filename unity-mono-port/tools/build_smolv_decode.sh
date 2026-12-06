#!/bin/zsh
# Build smolv_decode (SMOL-V -> SPIR-V) into $SMOLV_OUT (defaults to ${TMPDIR:-/tmp}/unity-mono-port/bin/smolv_decode
# so the shared repository stays pure source + scripts).
set -euo pipefail
T="${0:A:h}"
OUT_BIN="${SMOLV_OUT:-${TMPDIR:-/tmp}/unity-mono-port/bin/smolv_decode}"
S="${SMOLV_SRC_DIR:-${TMPDIR:-/tmp}/unity-mono-port/src/smolv}"
COMMIT=6303e979b59153ee7007fd14e06d3fed8687b64c

[[ -x "$OUT_BIN" ]] && exit 0
mkdir -p "$S" "${OUT_BIN:h}"

fetch() {  # file sha256
  [[ -f "$S/$1" ]] || curl -sSfL -o "$S/$1" "https://raw.githubusercontent.com/aras-p/smol-v/$COMMIT/source/$1"
  echo "$2  $S/$1" | shasum -a 256 -c - >/dev/null || { echo "CHECKSUM MISMATCH: $S/$1" >&2; exit 1; }
}
fetch smolv.h   a4ef18392b5fed85844dec70c8fffe23b69ade92c8bea13e2986c97ad8872ca1
fetch smolv.cpp 9943033373b9d0f8d411477010f874c1f39efc73067aa2beacc78ed186e017e2

xcrun clang++ -std=c++17 -O2 -I"$S" "$T/smolv_decode.cpp" "$S/smolv.cpp" -o "$OUT_BIN"
echo "[build_smolv_decode] built $OUT_BIN"
