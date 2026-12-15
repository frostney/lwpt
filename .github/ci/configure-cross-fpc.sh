#!/usr/bin/env bash
# Restore the native search paths on the consuming runner. Both the
# checkout directory and the active Xcode SDK can differ from the builder.
set -euo pipefail

prefix="$PWD/fpc-cross"
for tool in fpc instantfpc; do
  if [[ ! -f "$prefix/bin/$tool" || ! -x "$prefix/bin/$tool" ]]; then
    echo "Restored toolchain is missing executable $tool" >&2
    exit 1
  fi
done
sdk=$(xcrun --show-sdk-path)
cat > "$prefix/lib/fpc/etc/fpc.cfg" <<CONFIG
-Fu$prefix/lib/fpc/\$fpcversion/units/\$fpctarget/*
#ifdef darwin
-Fl$sdk/usr/lib
#endif
CONFIG
version=$("$prefix/bin/fpc" -iV)
if [[ $version != "$FPC_VERSION" ]]; then
  echo "Expected FPC $FPC_VERSION, restored $version" >&2
  exit 1
fi
echo "$prefix/bin" >> "$GITHUB_PATH"
