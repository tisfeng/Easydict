#!/bin/bash
# Run on macOS with Rust 1.101 and both Darwin targets installed.
set -euo pipefail
cd "$(dirname "$0")"
dest="$PWD/../Native"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp Cargo.toml Cargo.lock bridge.rs "$tmp"
git clone --quiet --depth 1 --branch v0.3.1 "${MILI_SOURCE:-https://github.com/kevinzhow/mili-tts.git}" "$tmp/upstream"
test "$(git -C "$tmp/upstream" rev-parse HEAD)" = 72c36fb7873e4e01b6928cb77bc3e277a4cde4f3
cd "$tmp"
export MACOSX_DEPLOYMENT_TARGET=14.0
for arch in aarch64 x86_64; do
    cargo build --locked --release --target "$arch-apple-darwin"
done
lipo -create target/*-apple-darwin/release/libeasydict_mili.a -output "$dest/libMiliNative.a"
for arch in arm64 x86_64; do
    lipo -archs "$dest/libMiliNative.a" | grep -qw "$arch"
done
