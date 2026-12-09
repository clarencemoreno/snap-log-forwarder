#!/usr/bin/env bash
# build-staging.sh — runs ON the staging/builder VM.
#
# Unpacks a source tarball (git archive of an already-merged SHA), builds the
# release binary under a hard cargo deadline, then verifies the artifact:
# ELF architecture and sha256. Emits machine-parseable summary lines.
#
# Usage: build-staging.sh <src.tar.gz>
set -euo pipefail

SRC_TGZ=${1:?usage: build-staging.sh <src.tar.gz>}
BUILD_ROOT=${BUILD_ROOT:-/var/lib/snap-staging/build}
CARGO_TIMEOUT=${CARGO_TIMEOUT:-900}   # 15-minute cargo deadline
BIN_NAME=${BIN_NAME:-snap-log-forwarder}
EXPECT_ARCH=${EXPECT_ARCH:-x86-64}

say() { printf 'build: %s\n' "$*"; }
fail() { printf 'build: %s\n' "$*" >&2; exit 1; }

command -v timeout >/dev/null 2>&1 || fail "timeout(1) missing"
export PATH="$HOME/.cargo/bin:$PATH"
command -v cargo >/dev/null 2>&1 || fail "cargo missing; run make vm-provision first"

[ -f "$SRC_TGZ" ] || fail "source tarball not found: $SRC_TGZ"

SRC_DIR="$BUILD_ROOT/src"
rm -rf "$SRC_DIR"
mkdir -p "$SRC_DIR" "$BUILD_ROOT"
tar -xzf "$SRC_TGZ" -C "$SRC_DIR"
cd "$SRC_DIR"

say "building $BIN_NAME (release, locked) with ${CARGO_TIMEOUT}s deadline ..."
START_S=$(date +%s)
if ! timeout "$CARGO_TIMEOUT" cargo build --locked --release --bin "$BIN_NAME"; then
  ELAPSED_S=$(( $(date +%s) - START_S ))
  fail "cargo build failed or exceeded ${CARGO_TIMEOUT}s (elapsed ${ELAPSED_S}s); no artifact is exposed"
fi
ELAPSED_S=$(( $(date +%s) - START_S ))

BIN="$SRC_DIR/target/release/$BIN_NAME"
[ -f "$BIN" ] || fail "cargo succeeded but binary missing: $BIN"

# Hard artifact verification: ELF architecture must match the target.
FILE_OUT="$(file "$BIN")"
say "file: $FILE_OUT"
case "$FILE_OUT" in
  *ELF*) ;;
  *) fail "artifact is not an ELF binary" ;;
esac
case "$FILE_OUT" in
  *"$EXPECT_ARCH"*) ;;
  *) fail "artifact architecture is not $EXPECT_ARCH ($FILE_OUT)" ;;
esac

sha256sum "$BIN"
say "BUILD_OK arch=$EXPECT_ARCH elapsed_s=$ELAPSED_S binary=$BIN"