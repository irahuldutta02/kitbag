#!/usr/bin/env bash
# Builds the TinyASR speech library (github.com/dkaraush/tinyasr, Apache-2.0) into vendor/tinyasr, where
# Package.swift picks it up. Needs Rust from rustup. Env: ARCHS (default: this Mac's architecture).
set -euo pipefail
cd "$(dirname "$0")/.."

REPO=https://github.com/dkaraush/tinyasr.git
COMMIT=c2e03f26442ab2e4b9e14c3919a85eede2f86d84  # pinned: review the changes before moving it
ARCHS="${ARCHS:-$(uname -m)}"
DIR=vendor/tinyasr
STAMP="$COMMIT $ARCHS tinylid"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

if [[ -f "$DIR/lib/libtinyasr.a" && "$(cat "$DIR/stamp" 2>/dev/null)" == "$STAMP" ]]; then exit 0; fi

# Homebrew's rustup is keg-only, so it is not on PATH by itself.
export PATH="$PATH:/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:$HOME/.cargo/bin"
command -v cargo >/dev/null || die "TinyASR needs Rust: brew install rustup && rustup default stable (or build with TINYASR=0)"

if [[ "$(git -C "$DIR/src" rev-parse HEAD 2>/dev/null || true)" != "$COMMIT" ]]; then
  rm -rf "$DIR/src"
  mkdir -p "$DIR/src"
  git -C "$DIR/src" init -q
  git -C "$DIR/src" remote add origin "$REPO"
  git -C "$DIR/src" sparse-checkout set src include  # the repo's bundled models are not needed
  git -C "$DIR/src" fetch -q --depth 1 --filter=blob:none origin "$COMMIT"
  git -C "$DIR/src" checkout -q FETCH_HEAD
  [[ "$(git -C "$DIR/src" rev-parse HEAD)" == "$COMMIT" ]] || die "could not check out the pinned TinyASR commit"
fi

LIBS=()
for a in $ARCHS; do
  target="$([[ "$a" == arm64 ]] && echo aarch64 || echo "$a")-apple-darwin"
  rustup target list --installed | grep -qx "$target" || die "missing Rust target: rustup target add $target"
  (cd "$DIR/src" && MACOSX_DEPLOYMENT_TARGET=14.0 CARGO_TARGET_DIR=../target \
    cargo build --release --features c-api --target "$target")
  LIBS+=("$DIR/target/$target/release/libtinyasr.a")
done

mkdir -p "$DIR/lib" "$DIR/include"
lipo -create "${LIBS[@]}" -output "$DIR/lib/libtinyasr.a"
cp "$DIR/src/include/tinyasr.h" "$DIR/src/include/tinylid.h" "$DIR/include/"
cp "$DIR/src/LICENSE" "$DIR/LICENSE"
printf 'module CTinyASR {\n  header "tinyasr.h"\n  header "tinylid.h"\n  export *\n}\n' > "$DIR/include/module.modulemap"
printf '%s' "$STAMP" > "$DIR/stamp"
