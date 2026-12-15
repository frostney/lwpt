#!/usr/bin/env bash
# Run from the directory containing dist/ on a Linux x64 runner.
set -euo pipefail

version=$1
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
tar -xzf "dist/lwpt-$version-linux-x64.tar.gz" -C "$work"
exe="$work/lwpt-$version-linux-x64/lwpt"
actual=$("$exe" --version)
test "$actual" = "lwpt $version"
mkdir "$work/hello"
cd "$work/hello"
"$exe" init --yes
"$exe" install
fpc @lwpt.cfg source/hello.pas
actual=$(./source/hello)
test "$actual" = "hello from hello"
"$exe" build
actual=$(./build/hello)
test "$actual" = "hello from hello"
