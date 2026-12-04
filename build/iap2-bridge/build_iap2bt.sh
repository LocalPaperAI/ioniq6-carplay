#!/bin/bash
# build_iap2bt.sh — build iap2bt for the unit on macOS.
#
# musl + static, non-PIE. rustc's musl target picks rcrt1.o (static-pie startup) by default, which
# produced a binary that segfaults at startup on a real kernel; forcing static relocation + -static
# switches it to crt1.o and the result runs (verified in QEMU: banner prints, config error as expected).
set -eu
D=$(cd "$(dirname "$0")" && pwd)
SHARE=${SHARE:-$D/../../third_party/ioniq5-mods/iap2-bridge}
T=${TOOLCHAIN:-$HOME/.rustup/toolchains/stable-aarch64-apple-darwin}
PATH="$T/bin:$PATH" CARGO_HOME="$HOME/.cargo" \
RUSTFLAGS="-C linker=$D/zig-ld.sh -C link-self-contained=yes -C relocation-model=static -C target-feature=+crt-static -C link-arg=-static" \
  "$T/bin/cargo" build --release --manifest-path "$SHARE/Cargo.toml" --target x86_64-unknown-linux-musl
BIN=$SHARE/target/x86_64-unknown-linux-musl/release/iap2bt
file "$BIN"
file "$BIN" | grep -q "ELF 64-bit LSB executable" || { echo "not a static ET_EXEC build: $BIN"; exit 1; }
echo "iap2bt: $BIN ($(shasum -a 256 "$BIN" | cut -c1-16))"
