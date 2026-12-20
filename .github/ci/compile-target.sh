#!/usr/bin/env bash
# One compiler invocation for CI binaries and tagged releases.
set -euo pipefail
PREFIX="$PWD/fpc-cross"
export PATH="$PREFIX/bin:$PWD/cross-binutils/bin:$PATH"

CPU=$1
OS=$2
TARGET="${CPU}-${OS}"

echo "Target: ${TARGET}"

case "$CPU" in
  x86_64)  CROSS_FPC="$PREFIX/lib/fpc/${FPC_VERSION}/ppcrossx64" ;;
  i386)    CROSS_FPC="$PREFIX/lib/fpc/${FPC_VERSION}/ppcross386" ;;
  aarch64) CROSS_FPC="$PREFIX/lib/fpc/${FPC_VERSION}/ppca64" ;;
  *) echo "Unknown CPU: $CPU" >&2; exit 1 ;;
esac

# Linker flags per target.
EXTRA_FLAGS=()
case "$OS" in
  linux)
    LIBDIR=$(find "$PWD/cross-libs/${CPU}-linux" -name "libc.so" -exec dirname {} \; | head -1)
    if [ -z "$LIBDIR" ]; then echo "::error::libc.so not found in cross-libs/${CPU}-linux"; exit 1; fi
    EXTRA_FLAGS=("-XP${CPU}-linux-" "-Fl${LIBDIR}")
    ;;
  win32|win64)
    EXTRA_FLAGS=("-Xm")
    ;;
  darwin)
    SDK_ROOT="$(xcrun --show-sdk-path)"
    SDK_LIB="${SDK_ROOT}/usr/lib"
    SDK_FRAMEWORKS="${SDK_ROOT}/System/Library/Frameworks"
    EXTRA_FLAGS=("-Fl${SDK_LIB}" "-k-F${SDK_FRAMEWORKS}")
    ;;
  *) echo "Unknown OS: $OS" >&2; exit 1 ;;
esac

# RTL + package paths per target.
RTL_DIR="$PREFIX/lib/fpc/${FPC_VERSION}/units/${TARGET}/rtl"
RTL_EXTRA_DIR="$PREFIX/lib/fpc/${FPC_VERSION}/units/${TARGET}/rtl-extra"
OBJPAS_DIR="$PREFIX/lib/fpc/${FPC_VERSION}/units/${TARGET}/rtl-objpas"
GEN_DIR="$PREFIX/lib/fpc/${FPC_VERSION}/units/${TARGET}/rtl-generics"
FCL_DIR="$PREFIX/lib/fpc/${FPC_VERSION}/units/${TARGET}/fcl-process"
PASZLIB_DIR="$PREFIX/lib/fpc/${FPC_VERSION}/units/${TARGET}/paszlib"
HASH_DIR="$PREFIX/lib/fpc/${FPC_VERSION}/units/${TARGET}/hash"
FCL_PASSRC_SRC="$PREFIX/share/fpcsrc/packages/fcl-passrc/src"
FCL_BASE_SRC="$PREFIX/share/fpcsrc/packages/fcl-base/src"
FCL_NET_SRC="$PREFIX/share/fpcsrc/packages/fcl-net/src"
OPENSSL_SRC="$PREFIX/share/fpcsrc/packages/openssl/src"
COMPRESSION_FLAGS=("-Fu$PASZLIB_DIR")
if [ -d "$HASH_DIR" ]; then
  COMPRESSION_FLAGS+=("-Fu${HASH_DIR}")
  echo "hash units: $(find "$HASH_DIR" -maxdepth 1 -name '*.ppu' | wc -l | tr -d ' ') .ppu files"
fi
RTL_FLAGS=("-Fu$RTL_DIR")
if [ -d "$RTL_EXTRA_DIR" ]; then
  RTL_FLAGS+=("-Fu${RTL_EXTRA_DIR}")
  echo "rtl-extra units: $(find "$RTL_EXTRA_DIR" -maxdepth 1 -name '*.ppu' | wc -l | tr -d ' ') .ppu files"
fi

require_dir() {
  local dir="$1"
  if [ ! -d "$dir" ]; then
    echo "::error::Missing directory for ${TARGET}: ${dir}"
    exit 1
  fi
}

require_unit() {
  local dir="$1"
  local unit="$2"
  if [ ! -f "$dir/${unit}.ppu" ]; then
    echo "::error::Missing ${unit}.ppu in ${dir} for ${TARGET}"
    exit 1
  fi
}

echo "RTL units: $(find "$RTL_DIR" -maxdepth 1 -name '*.ppu' | wc -l) .ppu files"
require_dir "$OBJPAS_DIR"
require_dir "$GEN_DIR"
require_dir "$FCL_DIR"
require_dir "$PASZLIB_DIR"
require_dir "$FCL_BASE_SRC"
require_dir "$FCL_PASSRC_SRC"
require_dir "$FCL_NET_SRC"
require_dir "$OPENSSL_SRC"
PASZLIB_COUNT="$(find "$PASZLIB_DIR" -maxdepth 1 -name '*.ppu' | wc -l | tr -d ' ')"
echo "paszlib units: ${PASZLIB_COUNT} .ppu files"
for unit in strutils dateutils variants; do
  require_unit "$OBJPAS_DIR" "$unit"
done
for unit in generics.collections generics.defaults; do
  require_unit "$GEN_DIR" "$unit"
done
for unit in process pipes; do
  require_unit "$FCL_DIR" "$unit"
done
# zdeflate backs the canonical tar.gz writer (ADR-0049); zinflate
# backs the gzip and zip readers.
for unit in zstream zdeflate zinflate; do
  require_unit "$PASZLIB_DIR" "$unit"
done
if [ ! -f "$PASZLIB_DIR/crc.ppu" ] && [ ! -f "$HASH_DIR/crc.ppu" ]; then
  echo "::error::Missing crc.ppu in paszlib/hash unit dirs for ${TARGET}"
  exit 1
fi
case "$OS" in
  win32|win64) require_unit "$RTL_DIR" winsock2 ;;
  *)
    if [ ! -f "$RTL_DIR/sockets.ppu" ] && [ ! -f "$RTL_EXTRA_DIR/sockets.ppu" ]; then
      echo "::error::Missing sockets.ppu in rtl/rtl-extra unit dirs for ${TARGET}"
      exit 1
    fi
    ;;
esac

mkdir -p build/compiled

# Single entry point: source/lwpt.pas. -Fu / -Fi paths mirror
# scripts/bootstrap.pas (LWPT's own bootstrap), extended with
# the cross-toolchain RTL + packages.
echo ""
echo "=== Building lwpt for ${TARGET} ==="
"$CROSS_FPC" -T"${OS}" -O4 -dPRODUCTION -Xs -CX -XX -B \
  -Sh \
  -Fusource -Fisource \
  -Fupackages/httpclient/source -Fipackages/httpclient/source \
  -Fupackages/cli/source        -Fipackages/cli/source \
  -Fupackages/semver/source     -Fipackages/semver/source \
  -Fupackages/toml/source       -Fipackages/toml/source \
  -Fupackages/testing/source    -Fipackages/testing/source \
  "${RTL_FLAGS[@]}" -Fu"$OBJPAS_DIR" -Fu"$GEN_DIR" -Fu"$FCL_DIR" "${COMPRESSION_FLAGS[@]}" \
  -Fu"$FCL_PASSRC_SRC" -Fi"$FCL_PASSRC_SRC" \
  -Fu"$FCL_BASE_SRC" -Fu"$FCL_NET_SRC" -Fu"$OPENSSL_SRC" \
  -FU"build/compiled" -FE"build" \
  "${EXTRA_FLAGS[@]}" \
  -dFPC_SOFT_FPUX80 \
  source/lwpt.pas

echo ""
echo "=== Build artefacts for ${TARGET} ==="
ls -la build/
