#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$HERE/../.." && pwd)"
SCRIPT="$REPO_DIR/deploy/resolve-titan-infra-helper.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASS=0
FAILS=0

bash -n "$SCRIPT"
PASS=$((PASS + 1))

mkdir -p "$WORK/home/code/projects/titan-infra-main/scripts"
touch "$WORK/home/code/projects/titan-infra-main/scripts/compiler_vm_reservation.py"
resolved="$(env -u COMPILER_VM_RESERVATION_HELPER HOME="$WORK/home" "$SCRIPT")"
if [ "$resolved" = "$WORK/home/code/projects/titan-infra-main/scripts/compiler_vm_reservation.py" ]; then
  PASS=$((PASS + 1))
  echo "ok resolver prefers titan-infra-main"
else
  FAILS=$((FAILS + 1))
  echo "FAIL resolver did not prefer titan-infra-main" >&2
fi

explicit="$WORK/explicit-helper.py"
touch "$explicit"
resolved="$(COMPILER_VM_RESERVATION_HELPER="$explicit" bash "$SCRIPT")"
if [ "$resolved" = "$explicit" ]; then
  PASS=$((PASS + 1))
  echo "ok explicit helper wins"
else
  FAILS=$((FAILS + 1))
  echo "FAIL explicit helper did not win" >&2
fi

if env -u COMPILER_VM_RESERVATION_HELPER HOME="$WORK/no-helper" "$SCRIPT" >/dev/null 2>&1; then
  FAILS=$((FAILS + 1))
  echo "FAIL resolver unexpectedly found no-helper case" >&2
else
  PASS=$((PASS + 1))
  echo "ok missing helper fails"
fi

if [ "$FAILS" -ne 0 ]; then
  echo "FAIL test_resolve_titan_infra_helper: $FAILS failed, $PASS passed" >&2
  exit 1
fi
echo "PASS test_resolve_titan_infra_helper: $PASS passed"
