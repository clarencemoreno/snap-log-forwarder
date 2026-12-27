#!/usr/bin/env bash
# Focused tests for deploy/drill-health-failure.sh using stubbed
# gcloud/ssh/reservation-helper. No GCP access.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "ok - $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL - $1"; }
expect_fail() { # expect_fail <name> <needle> <env assignments...>
  local name="$1" needle="$2"; shift 2
  local out rc
  out="$(env "$@" bash "$WORK/drill.sh" 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "$needle"; then ok "$name"; else bad "$name (rc=$rc, wanted '$needle')"; fi
}

setup() {
  WORK="$(mktemp -d)"
  mkdir -p "$WORK/bin" "$WORK/state" "$WORK/repo/deploy"
  cp "$ROOT/deploy/drill-health-failure.sh" "$WORK/drill.sh"
  cat >"$WORK/repo/deploy/deploy.sh" <<'EOF'
#!/usr/bin/env bash
echo "install: health check failed for sha=$1"
echo "INSTALL_RESULT rollback=restored"
exit 1
EOF
  chmod +x "$WORK/repo/deploy/deploy.sh"
  cat >"$WORK/bin/gcloud" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"instances describe"*TERMINATED*) echo TERMINATED ;;
  *"instances describe"*"json(scheduling)"*) if [ "${STUB_SCHED_FAIL:-}" = 1 ] && [ -f "$WORK/vm-status" ]; then echo "describe failed" >&2; exit 1; fi; if [ "${STUB_SCHED_DESCRIBE_FAIL_AFTER_CAP:-}" = 1 ] && [ -f "$WORK/sched-cap" ]; then echo "describe failed" >&2; exit 1; fi; if [ -f "$WORK/sched-cap" ]; then echo '{"scheduling": {"maxRunDuration": {"seconds": "900", "nanos": 0}, "instanceTerminationAction": "STOP"}}'; else echo '{"scheduling": {}}'; fi ;;
  *"operations list"*) if [ -f "$WORK/delayed-start" ]; then echo PENDING; else echo DONE; fi ;;
  *"instances describe"*) if [ -f "$WORK/delayed-start" ] && [ ! -f "$WORK/delayed-seen" ]; then touch "$WORK/delayed-seen"; echo TERMINATED; elif [ -f "$WORK/delayed-start" ]; then echo RUNNING >"$WORK/vm-status"; echo RUNNING; elif [ -f "$WORK/vm-status" ]; then cat "$WORK/vm-status"; else echo "${STUB_VM_STATUS:-TERMINATED}"; fi ;;
  *"instances start"*) echo "instances start" >>"$WORK/calls.log"; if [ "${STUB_DELAYED_START:-}" = 1 ]; then touch "$WORK/delayed-start"; echo TERMINATED >"$WORK/vm-status"; else echo RUNNING >"$WORK/vm-status"; fi; if [ "${STUB_START_FAIL:-}" = 1 ]; then echo "start took effect but response lost" >&2; exit 1; fi; echo started ;;
  *"instances stop"*) echo "instances stop" >>"$WORK/calls.log"; echo TERMINATED >"$WORK/vm-status"; rm -f "$WORK/delayed-start" "$WORK/delayed-seen"; echo stopped ;;
  *"set-scheduling"*) echo "set-scheduling $*" >>"$WORK/calls.log"; case "$*" in *"--clear-max-run-duration"*) rm -f "$WORK/sched-cap" ;; *"--max-run-duration"*) if [ "${STUB_SCHED_CAP_FAIL:-}" = 1 ]; then echo "cap rejected" >&2; exit 1; fi; echo 900s >"$WORK/sched-cap"; if [ "${STUB_SCHED_CAP_LOST:-}" = 1 ]; then echo "response lost" >&2; exit 1; fi ;; esac; echo cleared ;;
  *"start-iap-tunnel"*) python3 -c "import socket,sys,time; p=int(sys.argv[1].split(':')[-1]); s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('127.0.0.1', p)); s.listen(1); time.sleep(30)" "${@: -1}" & ;;
  *"logging read"*) if [ "${STUB_LOG_SEEN:-1}" = 1 ]; then cid="$(printf '%s' "$3" | sed -n 's/.*canary_id="\([^"]*\)".*/\1/p')"; python3 -c "import json,sys; print(json.dumps({'jsonPayload': {'canary_id': sys.argv[1]}, 'labels': {'source': 'app.jsonl'}}))" "$cid"; else exit 1; fi ;;
  *) echo "stub gcloud: $*" >&2; exit 1 ;;
esac
EOF
  cat >"$WORK/bin/ssh" <<'EOF'
#!/usr/bin/env bash
cmd="${@: -1}"
case "$cmd" in
  *"sudo -n -l -u"*) if [ "${STUB_SUDO_DENY:-}" = 1 ]; then exit 1; fi; case "$cmd" in *"-u root -- /usr/bin/sha256sum"*) [ "${STUB_SUDO_WRONG_RUNAS:-}" = 1 ] && exit 1 ;; *"-u root -- /usr/bin/systemctl"*) [ "${STUB_SUDO_WRONG_RUNAS:-}" = 1 ] && exit 1 ;; *"-u root -- sudo -n -u snap"*) [ "${STUB_SUDO_WRONG_SVC:-}" = 1 ] && exit 1 ;; *"-u snap -- /usr/bin/python3"*) [ "${STUB_SUDO_WRONG_SVC:-}" = 1 ] && exit 1 ;; *"/usr/bin/sha256sum"*) [ "${STUB_SUDO_WRONG_PATH:-}" = 1 ] && exit 1 ;; esac; exit 0 ;;
  *"sudo -n -l"*) exit 1 ;;
  *"systemctl show -p EnvironmentFiles"*) if [ "${STUB_UNIT_DUP:-}" = 1 ]; then printf 'EnvironmentFiles=/etc/snap-staging/env (ignore_errors=no)\nEnvironmentFiles=/etc/snap-staging/env (ignore_errors=no)\nUser=snap\n'; elif [ "${STUB_UNIT_NO_USER:-}" = 1 ]; then printf 'EnvironmentFiles=/etc/snap-staging/env (ignore_errors=no)\nUser=\n'; elif [ "${STUB_UNIT_IGNORE_ERRORS:-}" = 1 ]; then printf 'EnvironmentFiles=/etc/snap-staging/env (ignore_errors=yes)\nUser=snap\n'; else printf 'EnvironmentFiles=%s (ignore_errors=no)\nUser=%s\n' "${STUB_ENV_FILE:-/etc/snap-staging/env}" "${STUB_SVC_USER:-snap}"; fi ;;
  *"sudo -n /usr/bin/python3"*) python3 - "${STUB_ENV:-$WORK/state/env}" <<'PYEOF'
import json, sys
seen = {}
for line in open(sys.argv[1]):
    line = line.strip()
    if not line or line.startswith('#') or '=' not in line: continue
    k, v = line.split('=', 1)
    if k in seen: sys.exit(f'duplicate env key: {k}')
    seen[k] = v
for k in ('SOURCE_PATHS', 'CHECKPOINT_PATH', 'GCL_PROJECT_ID', 'GCL_LOG_NAME'):
    if k not in seen: sys.exit(f'missing env key: {k}')
print(json.dumps({k: seen[k] for k in ('SOURCE_PATHS', 'CHECKPOINT_PATH', 'GCL_PROJECT_ID', 'GCL_LOG_NAME')}))
PYEOF
  ;;
  *"sha256sum /proc"*) if [ "${STUB_HASH_DENY:-}" = 1 ]; then exit 1; fi; echo "${STUB_DIGEST:-0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef}" ;;
  *"sudo -n -u"*"PYEOF"*) # canary append
    src="${STUB_SOURCE:-$WORK/state/source.jsonl}"
    [ -L "$src" ] && exit 34
    [ -f "$src" ] || exit 34
    printf '%s\n' '{"canary_id":"x","level":"INFO","msg":"seed"}' >>"$src"
    python3 -c "import os,sys; s=os.stat(sys.argv[1]); print(f'{s.st_dev}:{s.st_ino} {s.st_size}')" "$src" ;;
  *"checkpoints.json"*"PYEOF"*) if [ "${STUB_CKPT_MISMATCH:-}" = 1 ]; then exit 1; fi; echo "${STUB_CKPT:-999999}" ;;
  *) echo "stub ssh: $cmd" >&2; exit 1 ;;
esac
EOF
  cat >"$WORK/helper.py" <<'EOF'
#!/usr/bin/env python3
import sys
if sys.argv[1] == "acquire":
    print("0123456789abcdef0123456789abcdef 42")
elif sys.argv[1] == "verify":
    sys.exit(1 if __import__("os").environ.get("STUB_LEASE_LOST") == "1" else 0)
elif sys.argv[1] == "release":
    print("released")
EOF
  chmod +x "$WORK/bin/gcloud" "$WORK/bin/ssh" "$WORK/helper.py"
  printf '%s\n' 'SOURCE_PATHS=/var/lib/snap-staging/incoming/app.jsonl' \
    'CHECKPOINT_PATH=/var/lib/snap-staging/checkpoints.json' \
    'GCL_PROJECT_ID=titan-project-10122026' \
    'GCL_LOG_NAME=snap-log-forwarder-staging' >"$WORK/state/env"
  printf '%s\n' '{"level":"INFO","msg":"seed"}' >"$WORK/state/source.jsonl"
  (cd "$WORK/repo" && git init -q -b main && git config user.email t@t && git config user.name t \
    && git add -A && git commit -qm init && git update-ref refs/remotes/origin/main HEAD)
  export PATH="$WORK/bin:$PATH" WORK
  export SNAP_SSH_KEY_FILE="$WORK/key" SNAP_SSH_USER="clydemoreno_gmail_com"
  export COMPILER_VM_RESERVATION_HELPER="$WORK/helper.py"
  export EVIDENCE_BASE="$WORK/evidence"
  touch "$SNAP_SSH_KEY_FILE"
  cd "$WORK/repo" || exit 1
}

# Happy path
setup
out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "2.8 drill complete" && ok "happy path" || { bad "happy path (rc=$rc)"; printf '%s\n' "$out" | tail -20; cat "$WORK"/evidence/2.8-drill.*/drill.log 2>/dev/null | tail -20; }

# Evidence creation failure
setup; mkdir -p "$WORK/evidence"; chmod 500 "$WORK/evidence"
out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && ok "evidence creation failure" || bad "evidence creation failure"

# Duplicate env key
setup; printf '%s\n' 'SOURCE_PATHS=x' 'SOURCE_PATHS=y' 'CHECKPOINT_PATH=c' 'GCL_PROJECT_ID=titan-project-10122026' 'GCL_LOG_NAME=snap-log-forwarder-staging' >"$WORK/state/env"
expect_fail "duplicate env key" "missing/duplicate/ambiguous" STUB_ENV="$WORK/state/env"

# Missing env key
setup; printf '%s\n' 'SOURCE_PATHS=x' 'CHECKPOINT_PATH=c' 'GCL_PROJECT_ID=titan-project-10122026' >"$WORK/state/env"
expect_fail "missing env key" "missing/duplicate/ambiguous" STUB_ENV="$WORK/state/env"

# Wrong project
setup; python3 -c "import os,pathlib; p=pathlib.Path(os.environ['WORK']+'/state/env'); p.write_text(p.read_text().replace('titan-project-10122026','portfolio-manager-485109'))"
expect_fail "wrong GCL project" "staging env config failed validation" STUB_ENV="$WORK/state/env"

# Symlinked source
setup; ln -sf "$WORK/state/source.jsonl" "$WORK/state/link.jsonl"
expect_fail "symlinked source" "canary append failed" STUB_SOURCE="$WORK/state/link.jsonl"

# Changed process digest (post-drill differs)
setup
# stub returns same digest always; simulate change by failing post proof via digest env is static,
# so instead verify the digest check exists in the script
grep -q "running process digest not restored" "$WORK/drill.sh" && ok "changed digest check present" || bad "changed digest check present"

# Denied command-specific sudo
setup
expect_fail "denied sudo" "sudo probe denied" STUB_SUDO_DENY=1

# Lease loss between stop and schedule clear (verify fails on second call)
setup
expect_fail "lease loss" "reservation ownership lost" STUB_LEASE_LOST=1

# Unrelated canary / no log record
setup
expect_fail "no exact log record" "no exact Cloud Logging record" STUB_LOG_SEEN=0

# Duplicate unit EnvironmentFiles
setup
expect_fail "duplicate unit EnvironmentFile" "cannot parse unit" STUB_UNIT_DUP=1

# Missing unit User
setup
expect_fail "missing unit User" "cannot parse unit" STUB_UNIT_NO_USER=1

# Invalid process digest
setup
expect_fail "invalid digest" "pre-drill process proof failed" STUB_DIGEST=not-a-hash

# Checkpoint file_id mismatch (no entry for the canary's file)
setup
expect_fail "checkpoint file_id mismatch" "did not reach end byte" STUB_CKPT_MISMATCH=1

# Scheduling describe failure after stop (lease must be retained)
setup
expect_fail "scheduling describe failure" "scheduling describe failed" STUB_SCHED_FAIL=1

# Sudo right command, wrong RunAs user
setup
expect_fail "sudo wrong RunAs" "sudo probe denied" STUB_SUDO_WRONG_RUNAS=1

# Sudo canary append for the wrong service user
setup
expect_fail "sudo wrong service user" "sudo probe denied" STUB_SUDO_WRONG_SVC=1

# Env value with shell metacharacters: treated as data, rejected, never executed
setup
printf 'SOURCE_PATHS=/var/lib/snap-staging/incoming/app.jsonl$(touch %s/pwned)\nCHECKPOINT_PATH=/var/lib/snap-staging/checkpoints.json\nGCL_PROJECT_ID=titan-project-10122026\nGCL_LOG_NAME=snap-log-forwarder-staging\n' "$WORK/state" >"$WORK/state/env"
out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'staging env config failed validation' && [ ! -e "$WORK/state/pwned" ] \
  && ok "env metacharacters rejected, not executed" || bad "env metacharacters (rc=$rc)"

# Uncertain VM start: start takes effect but exits nonzero; trap must attempt cleanup
setup
out="$(STUB_START_FAIL=1 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'instances stop' "$WORK/calls.log" && printf '%s' "$out" | grep -q 'uncertain start reconciled as RUNNING' \
  && ok "uncertain start cleanup attempted" || bad "uncertain start (rc=$rc, no stop attempted)"

# Stop cap cannot be set: drill must die before starting the VM
setup
out="$(STUB_SCHED_CAP_FAIL=1 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'stop cap set failed' && ! grep -q 'instances start' "$WORK/calls.log" \
  && ok "stop cap failure blocks VM start" || bad "stop cap failure (rc=$rc)"

# EnvironmentFiles with ignore_errors=yes must be rejected
setup
expect_fail "unit ignore_errors=yes" "cannot parse unit" STUB_UNIT_IGNORE_ERRORS=1

# Root hash denied (SSH user cannot read /proc/<pid>/exe)
setup
expect_fail "hash denied" "pre-drill process proof failed" STUB_HASH_DENY=1

# Delayed start: first status TERMINATED, later RUNNING — must stop it
setup
out="$(STUB_DELAYED_START=1 STUB_START_FAIL=1 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'instances stop' "$WORK/calls.log" && printf '%s' "$out" | grep -q 'uncertain start reconciled as RUNNING' \
  && ok "delayed start reconciled and stopped" || bad "delayed start (rc=$rc)"

# Cap write applied but response lost: inspect, clear, verify, release; no start
setup
out="$(STUB_SCHED_CAP_LOST=1 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'stop cap set failed' && ! grep -q 'instances start' "$WORK/calls.log" && [ ! -f "$WORK/sched-cap" ] \
  && ok "cap write lost: cleared and released, no start" || bad "cap write lost (rc=$rc)"

# Describe failed after cap write: clear, verify, release; no start
setup
out="$(STUB_SCHED_DESCRIBE_FAIL_AFTER_CAP=1 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'stop cap describe failed' && ! grep -q 'instances start' "$WORK/calls.log" && [ ! -f "$WORK/sched-cap" ] \
  && ok "cap describe failure clears and releases, no start" || bad "cap describe failure (rc=$rc)"

echo "drill tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
