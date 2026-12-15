#!/usr/bin/env bash
# Inputs for the macOS cross build. Change digests together with their
# URLs. The workflow includes this file in the cache key.
set -euo pipefail

fetch() {
  local file=$1 digest=$2 url=$3
  curl --fail --location --show-error --silent --connect-timeout 30 --max-time 600 --retry 3 --retry-max-time 900 "$url" -o "$file"
  printf '%s  %s\n' "$digest" "$file" | shasum -a 256 -c -
}

# Match the native bottle's source and the Linux startup fix in
# Homebrew/homebrew-core@94c30bd1ad2d70aee21702e42d84ec7519a277c8.
fetch source.tar.gz d542e349de246843d4f164829953d1f5b864126c5b62fd17c9b45b33e23d2f44 \
  "https://downloads.freepascal.org/fpc/dist/${FPC_VERSION}/source/fpc-${FPC_VERSION}.source.tar.gz"
fetch linux-arm64.diff 7fac043022a6f3ffa91287f856c2c4959fdc374ff9169a244eaf55a3897c76d8 \
  https://gitlab.com/freepascal.org/fpc/source/-/commit/a20a7e3497bccf3415bf47ccc55f133eb9d6d6a0.diff
mkdir fpc-source
tar xzf source.tar.gz --strip-components=1 -C fpc-source
patch -d fpc-source -p1 < linux-arm64.diff

fetch binutils.tar.bz2 f66390a661faa117d00fab2e79cf2dc9d097b42cc296bf3f8677d1e7b452dc3a \
  "https://ftp.gnu.org/gnu/binutils/binutils-${BINUTILS_VERSION}.tar.bz2"
tar xjf binutils.tar.bz2

base=https://github.com/LongDirtyAnimAlf/fpcupdeluxe/releases/download/crosslibs_all
fetch linux-x64.zip 4684a45a073238fdbf02c730ca26f8d2f2f9cc09b021fd1fdf3677948e7882e0 \
  "$base/Linux_AMD64_Ubuntu_2204.zip"
fetch linux-arm64.zip 3f7d776411e3f9023655c5eff900c08922fc4f8c0882624dcffdf14ecc89d158 \
  "$base/Linux_AArch64_Ubuntu_1804.zip"
mkdir -p cross-libs/x86_64-linux cross-libs/aarch64-linux
unzip -q linux-x64.zip -d cross-libs/x86_64-linux
unzip -q linux-arm64.zip -d cross-libs/aarch64-linux
