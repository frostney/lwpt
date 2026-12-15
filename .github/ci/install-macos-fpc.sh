#!/usr/bin/env bash
# Install into the job's temporary directory. Building the current formula
# from source on Intel can fail before a single test program has compiled.
set -euo pipefail

# Homebrew/homebrew-core@94c30bd1ad2d70aee21702e42d84ec7519a277c8
# Formula/f/fpc.rb, 3.2.2_1 (arm64_sequoia and sonoma).
expected_version=3.2.2
target=${1:?expected aarch64-darwin or x86_64-darwin}
case "$target" in
  aarch64-darwin) digest=075f0b14b19da5236d2bb421450d1b86fb816bc62a9bb0adaf97404662f9ab02 ;;
  x86_64-darwin)  digest=c5fb604a561ff84c67c6a93f2be94adf6f74b7ddbeb9cdfc1def6929ed2a8e59 ;;
  *) echo "Unsupported macOS compiler target: $target" >&2; exit 1 ;;
esac

prefix=$(mktemp -d "${RUNNER_TEMP:?}/lwpt-fpc.XXXXXXXX")
cd "$prefix"
# GHCR accepts this anonymous pull token for public Homebrew bottles.
curl --fail --show-error --silent --location --retry 3 \
  --connect-timeout 30 --max-time 120 --retry-max-time 240 \
  -H 'Authorization: Bearer QQ==' \
  "https://ghcr.io/v2/homebrew/core/fpc/blobs/sha256:$digest" -o bottle.tar.gz
printf '%s  bottle.tar.gz\n' "$digest" | shasum -a 256 -c -
tar -xzf bottle.tar.gz --strip-components=2
rm bottle.tar.gz

# Replace the bottle's absolute Cellar and SDK paths. Both the driver and
# InstantFPC must find the freshly installed compiler on PATH.
export PATH="$prefix/bin:$PATH"
version=$(bin/fpc -iV)
cpu=$(bin/fpc -iTP)
os=$(bin/fpc -iTO)
actual="$cpu-$os"
if [[ $version != "$expected_version" || $actual != "$target" ]]; then
  echo "Expected FPC $expected_version for $target, got $version for $actual" >&2
  exit 1
fi
bin/fpcmkcfg -p -d "basepath=$prefix/lib/fpc/$version" -o "$prefix/etc/fpc.cfg"
sdk=$(xcrun --show-sdk-path)
echo "-Fl$sdk/usr/lib" >> etc/fpc.cfg
cat > smoke.pas <<'PASCAL'
program smoke;
uses
  Process,
  SysUtils;
begin
  WriteLn('native compiler ready')
end.
PASCAL
bin/fpc smoke.pas
native=$(./smoke)
instant=$(INSTANTFPCCACHE="$prefix/cache" bin/instantfpc smoke.pas)
if [[ $native != 'native compiler ready' || $instant != "$native" ]]; then
  echo "Native smoke failed for $target" >&2
  exit 1
fi
echo "Verified FPC $version for $actual"
echo "$prefix/bin" >> "${GITHUB_PATH:?}"
