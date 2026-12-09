#!/usr/bin/env bash
# build-staging.sh — runs ON the staging/builder VM.
#
# Unpacks a source tarball (git archive of an already-merged SHA), runs the
# test suite, builds the release binary under a hard cargo deadline, then
# verifies the artifact: ELF architecture and sha256. Emits a build manifest
# (same KEY=VALUE schema as deploy/make-build-manifest.sh on the deploy
# branch, for deploy.sh's PREBUILT_BIN mode) plus machine-parseable summary
# lines.
#
# Usage: build-staging.sh <src.tar.gz>
set -euo pipefail

SRC_TGZ=${1:?usage: build-staging.sh <src.tar.gz>}
BUILD_ROOT=${BUILD_ROOT:-/var/lib/snap-staging/build}
CARGO_TIMEOUT=${CARGO_TIMEOUT:-900}   # 15-minute cargo deadline
TEST_TIMEOUT=${TEST_TIMEOUT:-900}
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

# Test gate: the same clean SHA and toolchain must pass the suite on the
# builder before any artifact is exposed (review requirement).
say "running cargo test --locked -- --test-threads=1 (deadline ${TEST_TIMEOUT}s) ..."
TEST_START_S=$(date +%s)
if ! timeout "$TEST_TIMEOUT" cargo test --locked -- --test-threads=1 > "$BUILD_ROOT/test.log" 2>&1; then
  ELAPSED_S=$(( $(date +%s) - TEST_START_S ))
  tail -5 "$BUILD_ROOT/test.log" >&2 || true
  fail "cargo test failed or exceeded ${TEST_TIMEOUT}s (elapsed ${ELAPSED_S}s); no artifact is exposed"
fi
TEST_ELAPSED_S=$(( $(date +%s) - TEST_START_S ))
# Aggregate EVERY 'test result:' line (lib + doc-tests etc.); the last line
# alone can be a 0-test doc-test summary and would understate the record.
TEST_SUMMARY="$(awk '/^test result:/{p+=$4; f+=$6} END{printf "%d passed, %d failed", p, f}' "$BUILD_ROOT/test.log")"
say "tests passed in ${TEST_ELAPSED_S}s: ${TEST_SUMMARY}"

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

# Build manifest (KEY=VALUE, compatible with deploy.sh PREBUILT_BIN mode).
# Inline here so this branch stays independent of the deploy branch's
# make-build-manifest.sh; dedupe when the branches merge.
case "$(uname -m)" in
  x86_64) MANIFEST_ARCH=x86-64 ;;
  aarch64) MANIFEST_ARCH=arm64 ;;
  *) MANIFEST_ARCH="$(uname -m)" ;;
esac
MANIFEST_FILE="$BUILD_ROOT/build-manifest.env"
cat > "$MANIFEST_FILE" <<EOF
GIT_SHA=${GIT_SHA:-unknown}
ARTIFACT_SHA256=$(awk '{print $1}' <<< "$(sha256sum "$BIN")")
ARCH=$MANIFEST_ARCH
OS=$(uname -s)
RUSTC=$(rustc -V 2>/dev/null || echo unknown)
CARGO=$(cargo -V 2>/dev/null || echo unknown)
BUILDER=$(id -un)@$(hostname)
BUILT_AT=$(date -u +%FT%TZ)
TESTS=cargo test --locked -- --test-threads=1: ${TEST_SUMMARY:-see $BUILD_ROOT/test.log}
BUILD_ELAPSED_S=$ELAPSED_S
TEST_ELAPSED_S=$TEST_ELAPSED_S
EOF
cat "$MANIFEST_FILE"
say "manifest written to $MANIFEST_FILE"
say "BUILD_OK arch=$MANIFEST_ARCH elapsed_s=$ELAPSED_S binary=$BIN"