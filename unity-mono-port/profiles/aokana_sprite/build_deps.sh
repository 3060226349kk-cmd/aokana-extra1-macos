#!/bin/zsh
# Build or APFS-clone static arm64 codec libraries (libogg, libopus 1.3.1, libopusfile, libwebp, libsharpyuv)
# required by the aokana_sprite profile's native aokanaproc implementation.
# Supports DEPS_CACHE_DIR (or ~/.cache / _shared/cache) for sub-second APFS copy-on-write cloning.
set -euo pipefail

SHARED_ROOT="${0:A:h:h:h}"
PROJ_DIR="${PROJ_DIR:-$PWD}"
OUT="${DEPS_OUT_DIR:-${DEPS_DIR:-$PROJ_DIR/build/deps}}"
SRC="${DEPS_SRC_DIR:-$PROJ_DIR/build/src}"

REQUIRED_LIBS=(libogg.a libopus.a libopusfile.a libwebp.a libsharpyuv.a)

has_all_libs() {
  local d="$1"
  [[ -d "$d/include" && -f "$d/include/webp/decode.h" ]] || return 1
  [[ -f "$d/include/opus/opusfile.h" || -f "$d/include/opusfile.h" ]] || return 1
  for a in "${REQUIRED_LIBS[@]}"; do
    [[ -f "$d/lib/$a" ]] || return 1
    lipo -archs "$d/lib/$a" 2>/dev/null | grep -qw arm64 || return 1
  done
  return 0
}

if has_all_libs "$OUT"; then
  echo "[build_deps] reusing existing arm64 static codecs in $OUT"
  exit 0
fi

for cand in "${DEPS_CACHE_DIR:-}" "$HOME/Projects/Gal/_shared/cache/deps/aokana_sprite"; do
  [[ -n "$cand" ]] || continue
  if has_all_libs "$cand"; then
    mkdir -p "$OUT"
    rm -rf "$OUT/include" "$OUT/lib"
    cp -cR "$cand/include" "$OUT/include" 2>/dev/null || cp -pR "$cand/include" "$OUT/include"
    cp -cR "$cand/lib" "$OUT/lib" 2>/dev/null || cp -pR "$cand/lib" "$OUT/lib"
    echo "[build_deps] cloned arm64 static codecs from $cand -> $OUT"
    exit 0
  fi
done

mkdir -p "$SRC" "$OUT"
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export MACOSX_DEPLOYMENT_TARGET=13.0
export CFLAGS="-arch arm64 -O2 -mmacosx-version-min=13.0 -isysroot $SDKROOT"
export LDFLAGS="-arch arm64 -mmacosx-version-min=13.0 -isysroot $SDKROOT"
export PKG_CONFIG_PATH="$OUT/lib/pkgconfig"

fetch() {  # url sha256
  local f="$SRC/${1##*/}"
  [[ -f "$f" ]] || curl -sSfL -o "$f" "$1"
  echo "$2  $f" | shasum -a 256 -c - >/dev/null || { echo "CHECKSUM MISMATCH: $f" >&2; exit 1; }
  echo "$f"
}

build() {  # tarball dirname configure-args...
  local tb="$1" dir="$2"; shift 2
  [[ -f "$OUT/.built-$dir" ]] && { echo "[build_deps] skip $dir"; return; }
  rm -rf "$SRC/$dir"
  tar -xf "$tb" -C "$SRC"
  (
    cd "$SRC/$dir"
    ./configure --prefix="$OUT" --host=aarch64-apple-darwin --disable-shared --enable-static "$@" >/dev/null
    make -j8 >/dev/null
    make install >/dev/null
  )
  touch "$OUT/.built-$dir"
  echo "[build_deps] built $dir"
}

build "$(fetch https://downloads.xiph.org/releases/ogg/libogg-1.3.5.tar.gz 0eb4b4b9420a0f51db142ba3f9c64b333f826532dc0f48c6410ae51f4799b664)" libogg-1.3.5
build "$(fetch https://downloads.xiph.org/releases/opus/opus-1.3.1.tar.gz 65b58e1e25b2a114157014736a3d9dfeaad8d41be1c8179866f144a2fb44ff9d)" opus-1.3.1 --disable-doc --disable-extra-programs
build "$(fetch https://downloads.xiph.org/releases/opus/opusfile-0.12.tar.gz 118d8601c12dd6a44f52423e68ca9083cc9f2bfe72da7a8c1acb22a80ae3550b)" opusfile-0.12 --disable-http --disable-examples --disable-doc
build "$(fetch https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.6.0.tar.gz e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564)" libwebp-1.6.0 --disable-libwebpmux --disable-libwebpdemux --disable-libwebpdecoder --disable-gl --disable-sdl --disable-png --disable-jpeg --disable-tiff --disable-gif --disable-wic --disable-threading

for a in "$OUT/lib/"*.a; do lipo -info "$a"; done
