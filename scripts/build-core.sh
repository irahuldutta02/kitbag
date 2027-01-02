#!/usr/bin/env bash
# Builds Kitbag's Rust backend (Rust/core) into vendor/kitbag-core, with its Swift side, where
# Package.swift picks it up. Run it after changing Rust code; scripts/build.sh does so by itself.
# Env: ARCHS (default: this Mac's architecture).
set -euo pipefail
cd "$(dirname "$0")/.."

ARCHS="${ARCHS:-$(uname -m)}"
OUT=vendor/kitbag-core
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# Homebrew's rustup is keg-only, so it is not on PATH by itself.
export PATH="$PATH:/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:$HOME/.cargo/bin"
command -v cargo >/dev/null || die "Kitbag needs Rust: brew install rustup && rustup default stable"
export MACOSX_DEPLOYMENT_TARGET=14.0

LIBS=()
for a in $ARCHS; do
  target="$([[ "$a" == arm64 ]] && echo aarch64 || echo "$a")-apple-darwin"
  rustup target list --installed | grep -qx "$target" || die "missing Rust target: rustup target add $target"
  cargo build --manifest-path Rust/Cargo.toml --locked --release -p kitbag-core --target "$target"
  LIBS+=("Rust/target/$target/release/libkitbag_core.a")
done

# The Swift side is written from the library itself, so the two can't drift apart.
GEN="$(mktemp -d)"
trap 'rm -rf "$GEN"' EXIT
(cd Rust && cargo run --locked --quiet -p bindgen -- \
  generate "../${LIBS[0]}" --language swift --no-format --out-dir "$GEN")

mkdir -p "$OUT/lib" "$OUT/include" "$OUT/swift"
# Only replaced when different, so an unchanged core doesn't make Swift compile everything again.
put() { cmp -s "$1" "$2" || cp "$1" "$2"; }
lipo -create "${LIBS[@]}" -output "$GEN/libkitbag_core.a"
put "$GEN/libkitbag_core.a" "$OUT/lib/libkitbag_core.a"
put "$GEN/kitbag_coreFFI.h" "$OUT/include/kitbag_coreFFI.h"
put "$GEN/kitbag_coreFFI.modulemap" "$OUT/include/module.modulemap"
put "$GEN/kitbag_core.swift" "$OUT/swift/kitbag_core.swift"
