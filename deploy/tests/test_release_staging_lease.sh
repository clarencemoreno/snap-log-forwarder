#!/usr/bin/env bash
# Focused tests for deploy/release-staging-lease.sh using stubbed
# gcloud + reservation helper. No GCP access.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL - $1"; }

setup() {
  WORK="$(mktemp -d)"
  mkdir -p "$WORK/bin"
  cp "$ROOT/deploy/release-staging-lease.sh" "$WORK/release.sh"
  cat >"$WORK/bin/gcloud" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"instances describe"*"json(scheduling)"*) if [ "${STUB_SCHED_DESCRIBE_FAIL:-}" = 1 ]; then echo "describe failed" >&2; exit 1; fi; if [ -f "$WORK/sched-set" ]; then echo '{"scheduling": {"maxRunDuration": {"seconds": "900", "nanos": 0}, "instanceTerminationAction": "STOP"}}'; else echo '{"scheduling": {}}'; fi ;;
  *"instances describe"*) echo "${STUB_VM_STATUS:-TERMINATED}" ;;
  *"set-scheduling"*) echo "set-scheduling $*" >>"$WORK/calls.log"; if [ "${STUB_CLEAR_FAIL:-}" = 1 ]; then echo "clear failed" >&2; exit 1; fi; rm -f "$WORK/sched-set"; echo cleared ;;
  *) echo "stub gcloud: $*" >&2; exit 1 ;;
esac
EOF
  cat >"$WORK/helper.py" <<'EOF'
#!/usr/bin/env python3
import os, sys
if sys.argv[1] == "verify":
    # After release, verify must fail (reservation absent).
    sys.exit(1 if os.path.exists(os.environ["WORK"] + "/released") else 0)
elif sys.argv[1] == "release":
    if os.environ.get("STUB_RELEASE_FAIL") == "1":
        sys.exit(1)
    open(os.environ["WORK"] + "/released", "w").close()
    print("released")
EOF
  chmod +x "$WORK/bin/gcloud" "$WORK/helper.py"
  export PATH="$WORK/bin:$PATH" WORK
  export COMPILER_VM_RESERVATION_HELPER="$WORK/helper.py"
  export RESERVATION_RUN_ID="0123456789abcdef0123456789abcdef" RESERVATION_GENERATION="42"
  unset STUB_VM_STATUS STUB_SCHED_DESCRIBE_FAIL STUB_CLEAR_FAIL STUB_RELEASE_FAIL
  export STUB_VM_STATUS STUB_SCHED_DESCRIBE_FAIL STUB_CLEAR_FAIL STUB_RELEASE_FAIL
}

# Happy path: verify -> TERMINATED -> clear -> verify clear -> release -> absent
setup
out="$(bash "$WORK/release.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'release-staging-lease complete' && [ -f "$WORK/released" ] \
  && ok "happy path" || { bad "happy path (rc=$rc)"; printf '%s\n' "$out"; }

# VM not TERMINATED: refuse, no clear, no release
setup; STUB_VM_STATUS=RUNNING
out="$(bash "$WORK/release.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'not TERMINATED' && [ ! -f "$WORK/released" ] && ! grep -q 'set-scheduling' "$WORK/calls.log" 2>/dev/null \
  && ok "RUNNING VM refused" || bad "RUNNING VM (rc=$rc)"

# Scheduling describe failure: retain, no release
setup; STUB_SCHED_DESCRIBE_FAIL=1
out="$(bash "$WORK/release.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'scheduling describe failed' && [ ! -f "$WORK/released" ] \
  && ok "describe failure retains lease" || bad "describe failure (rc=$rc)"

# Clear failure: retain, no release
setup; STUB_CLEAR_FAIL=1
out="$(bash "$WORK/release.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'scheduling clear failed' && [ ! -f "$WORK/released" ] \
  && ok "clear failure retains lease" || bad "clear failure (rc=$rc)"

# Release failure: exit nonzero
setup; STUB_RELEASE_FAIL=1
out="$(bash "$WORK/release.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'release failed' \
  && ok "release failure reported" || bad "release failure (rc=$rc)"

# Invalid identity: refuse before any mutation
setup; RESERVATION_RUN_ID="not-a-run-id"
out="$(bash "$WORK/release.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'invalid reservation identity' && [ ! -f "$WORK/released" ] \
  && ok "invalid identity refused" || bad "invalid identity (rc=$rc)"

# Identity from file
setup; unset RESERVATION_RUN_ID RESERVATION_GENERATION
printf '%s %s\n' "0123456789abcdef0123456789abcdef" "42" > "$WORK/identity"
out="$(RESERVATION_IDENTITY_FILE="$WORK/identity" bash "$WORK/release.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && [ -f "$WORK/released" ] && ok "identity from file" || bad "identity from file (rc=$rc)"

echo "release-staging-lease tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
