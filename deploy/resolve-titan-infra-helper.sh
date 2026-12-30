#!/usr/bin/env bash
# Resolve the reviewed Titan-Infra compiler VM reservation helper.
set -euo pipefail

if [ -n "${COMPILER_VM_RESERVATION_HELPER:-}" ]; then
  [ -f "$COMPILER_VM_RESERVATION_HELPER" ] || exit 1
  printf '%s\n' "$COMPILER_VM_RESERVATION_HELPER"
  exit 0
fi

for candidate in \
  "$HOME/code/projects/titan-infra-main/scripts/compiler_vm_reservation.py" \
  "$HOME/code/projects/titan-infra/scripts/compiler_vm_reservation.py" \
  "$HOME/code/titan-infra/scripts/compiler_vm_reservation.py" \
  "$HOME/titan-infra/scripts/compiler_vm_reservation.py" \
  "$HOME/Titan-Infra/scripts/compiler_vm_reservation.py" \
  "$HOME/projects/titan-infra/scripts/compiler_vm_reservation.py" \
  "$HOME/.codex/worktrees/compiler-vm-lifecycle-implementation/titan-infra/scripts/compiler_vm_reservation.py" \
  "$HOME/.codex/worktrees/compiler-vm-lifecycle-ownership/titan-infra/scripts/compiler_vm_reservation.py"; do
  if [ -f "$candidate" ]; then
    printf '%s\n' "$candidate"
    exit 0
  fi
done

detected="$(
  find "$HOME" -maxdepth 5 -type f \
    -path '*titan-infra*/scripts/compiler_vm_reservation.py' \
    2>/dev/null | sort | head -1
)" || true
if [ -n "$detected" ]; then
  printf '%s\n' "$detected"
  exit 0
fi

exit 1
