#!/usr/bin/env bash
# make-build-manifest.sh — emit the trusted build manifest consumed by
# deploy.sh's opt-in PREBUILT_BIN mode. Run this ON the builder, right after
# the release build, so the manifest binds the artifact the builder produced.
#
# Usage: make-build-manifest.sh <binary> <full-git-sha> [--out FILE]
#
# Optional environment (recorded verbatim, for the audit trail):
#   TESTS_SUMMARY    path to a file whose contents record the test results
#                    (e.g. 'cargo test --locked: 43 passed, 0 failed')
#   BUILD_ELAPSED_S  release build elapsed seconds
#   TEST_ELAPSED_S   test-run elapsed seconds
#
# The manifest is x86-64-only by design: the approved staging/production
# target architecture is Linux x86-64, and deploy.sh refuses anything else.
set -euo pipefail

BIN="${1:?usage: make-build-manifest.sh <binary> <full-git-sha> [--out FILE]}"
SHA="${2:?usage: make-build-manifest.sh <binary> <full-git-sha> [--out FILE]}"
OUT=""
if [ "${3:-}" = "--out" ] && [ -n "${4:-}" ]; then OUT="$4"; fi

fail() { echo "make-build-manifest: $*" >&2; exit 1; }
[ -f "$BIN" ] || fail "binary not found: $BIN"
printf '%s' "$SHA" | grep -Eq '^[0-9a-f]{40}$' || fail "GIT_SHA must be a full 40-hex commit SHA"
[ "$(uname -s)" = "Linux" ] || fail "manifest producer must run on Linux (got $(uname -s))"
[ "$(uname -m)" = "x86_64" ] || fail "manifest producer must run on x86_64 (got $(uname -m))"

FILE_OUT="$(file "$BIN")"
case "$FILE_OUT" in *ELF*x86-64*) ;; *) fail "binary is not an ELF x86-64 artifact: $FILE_OUT" ;; esac

if command -v sha256sum >/dev/null 2>&1; then SUM="$(sha256sum "$BIN" | awk '{print $1}')"
else SUM="$(shasum -a 256 "$BIN" | awk '{print $1}')"; fi

TESTS="not recorded"
if [ -n "${TESTS_SUMMARY:-}" ] && [ -f "${TESTS_SUMMARY:-}" ]; then
  TESTS="$(tr '\n\t' '  ' < "$TESTS_SUMMARY")"
fi

MANIFEST="GIT_SHA=$SHA
ARTIFACT_SHA256=$SUM
ARCH=x86-64
OS=Linux
RUSTC=$(rustc -V 2>/dev/null || echo unknown)
CARGO=$(cargo -V 2>/dev/null || echo unknown)
BUILDER=$(id -un)@$(hostname)
BUILT_AT=$(date -u +%FT%TZ)
TESTS=$TESTS
BUILD_ELAPSED_S=${BUILD_ELAPSED_S:-unknown}
TEST_ELAPSED_S=${TEST_ELAPSED_S:-unknown}"

if [ -n "$OUT" ]; then
  printf '%s\n' "$MANIFEST" > "$OUT"
  echo "make-build-manifest: wrote $OUT"
else
  printf '%s\n' "$MANIFEST"
fi