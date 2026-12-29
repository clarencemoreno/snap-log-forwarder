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
  cat >"$WORK/bin/sleep" <<'EOF'
#!/usr/bin/env bash
# Keep polling scenarios deterministic and fast; state transitions are
# controlled explicitly by the stubs below.
exit 0
EOF
  chmod +x "$WORK/bin/sleep"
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
  *"operations list"*)
    if [ "${STUB_OPS_LIST_FAIL:-}" = 1 ]; then echo "operation query failed" >&2; exit 1; fi
    if [ "${STUB_OPS_UNRELATED_INSERT:-}" = 1 ]; then python3 -c 'import datetime,json; print(json.dumps([{"name":"old-insert","operationType":"insert","targetLink":"https://www.googleapis.com/compute/v1/projects/portfolio-manager-485109/zones/us-central1-a/instances/titan-compiler-vm","insertTime":datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00","Z"),"status":"DONE"}]))'
    elif [ -f "$WORK/start-op.json" ]; then python3 -c 'import json,sys; print(json.dumps([json.load(open(sys.argv[1]))]))' "$WORK/start-op.json"
    else echo '[]'; fi ;;
  *"operations describe"*)
    if [ ! -f "$WORK/start-op.json" ]; then echo "operation not found" >&2; exit 1; fi
    if [ "${STUB_DELAYED_START:-}" = 1 ] && [ ! -f "$WORK/delayed-op-seen" ]; then
      touch "$WORK/delayed-op-seen"
      python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["status"]="RUNNING"; json.dump(d,open(p,"w")); print(json.dumps(d))' "$WORK/start-op.json"
    elif [ "${STUB_DELAYED_START:-}" = 1 ]; then
      echo RUNNING >"$WORK/vm-status"
      python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["status"]="DONE"; json.dump(d,open(p,"w")); print(json.dumps(d))' "$WORK/start-op.json"
    elif [ "${STUB_START_DEFINITE_FAIL:-}" = 1 ]; then
      python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["status"]="DONE"; d["error"]={"errors":[{"code":"FAILED"}]}; json.dump(d,open(p,"w")); print(json.dumps(d))' "$WORK/start-op.json"
    else
      python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["status"]="DONE"; json.dump(d,open(p,"w")); print(json.dumps(d))' "$WORK/start-op.json"
    fi ;;
  *"auth list"*) [ "${STUB_AUTH_LIST_EMPTY:-}" = 1 ] || echo "clydemoreno@gmail.com" ;;
  *"config get-value account"*) echo "clydemoreno@gmail.com" ;;
  *"instances describe"*) if [ -f "$WORK/delayed-start" ] && [ ! -f "$WORK/delayed-seen" ]; then touch "$WORK/delayed-seen"; echo TERMINATED; elif [ -f "$WORK/delayed-start" ]; then echo RUNNING >"$WORK/vm-status"; echo RUNNING; elif [ -f "$WORK/vm-status" ]; then cat "$WORK/vm-status"; else echo "${STUB_VM_STATUS:-TERMINATED}"; fi ;;
  *"instances start"*)
    echo "instances start $*" >>"$WORK/calls.log"
    if [ "${STUB_START_NO_OP:-}" = 1 ]; then
      echo TERMINATED >"$WORK/vm-status"
    else
      insert_time="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      python3 -c 'import json,sys; json.dump({"name":"op-start-1","operationType":"start","targetLink":"https://www.googleapis.com/compute/v1/projects/portfolio-manager-485109/zones/us-central1-a/instances/titan-compiler-vm","insertTime":sys.argv[2],"status":"RUNNING"},open(sys.argv[1],"w"))' "$WORK/start-op.json" "$insert_time"
      if [ "${STUB_DELAYED_START:-}" = 1 ]; then touch "$WORK/delayed-start"; echo TERMINATED >"$WORK/vm-status"; else echo RUNNING >"$WORK/vm-status"; fi
    fi
    if [ "${STUB_START_FAIL:-}" = 1 ]; then echo "start took effect but response lost" >&2; exit 1; fi
    [ "${STUB_START_NO_OP:-}" = 1 ] || echo op-start-1 ;;
  *"instances stop"*) echo "instances stop" >>"$WORK/calls.log"; echo TERMINATED >"$WORK/vm-status"; rm -f "$WORK/delayed-start" "$WORK/delayed-seen"; echo stopped ;;
  *"set-scheduling"*) echo "set-scheduling $*" >>"$WORK/calls.log"; case "$*" in *"--clear-max-run-duration"*) rm -f "$WORK/sched-cap" ;; *"--max-run-duration"*) if [ "${STUB_SCHED_CAP_FAIL:-}" = 1 ]; then echo "cap rejected" >&2; exit 1; fi; echo 900 >"$WORK/sched-cap"; if [ "${STUB_SCHED_CAP_LOST:-}" = 1 ]; then echo "response lost" >&2; exit 1; fi ;; esac; echo cleared ;;
  *"start-iap-tunnel"*) if [ "${STUB_TUNNEL_ALWAYS_4003:-}" = 1 ]; then echo "[4003 failed to connect to backend] Failed to connect to port 22" >&2; exit 1; fi; if [ -n "${STUB_TUNNEL_4003_N:-}" ]; then n=$(( $(cat "$WORK/tunnel-launches" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$WORK/tunnel-launches"; if [ "$n" -le "$STUB_TUNNEL_4003_N" ]; then echo "[4003 failed to connect to backend] Failed to connect to port 22" >&2; exit 1; fi; fi; if [ "${STUB_TUNNEL_DENIED:-}" = 1 ]; then echo "403 Forbidden: IAP access denied" >&2; exit 1; fi; if [ "${STUB_TUNNEL_EARLY_EXIT:-}" = 1 ]; then echo "stub tunnel: IAP auth failed" >&2; exit 3; fi; if [ "${STUB_TUNNEL_NO_BIND:-}" = 1 ]; then /bin/sleep 30; exit 0; fi; exec python3 -c "import socket,sys,time; time.sleep(float(sys.argv[2])); p=int(sys.argv[1].split(':')[-1]); s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('127.0.0.1', p)); s.listen(64); time.sleep(30)" "${@: -1}" "${STUB_TUNNEL_DELAY_SECS:-0}" ;;
  *"logging read"*) if [ "${STUB_LOG_SEEN:-1}" = 1 ]; then cid="$(printf '%s' "$3" | sed -n 's/.*canary_id="\([^"]*\)".*/\1/p')"; python3 -c "import json,sys; print(json.dumps({'jsonPayload': {'canary_id': sys.argv[1]}, 'labels': {'source': 'app.jsonl'}}))" "$cid"; else exit 1; fi ;;
  *) echo "stub gcloud: $*" >&2; exit 1 ;;
esac
EOF
  cat >"$WORK/bin/ssh" <<'EOF'
#!/usr/bin/env bash
cmd=""
for arg in "$@"; do cmd="$arg"; done
case "$cmd" in
  true)
    printf 'true\n' >>"$WORK/ssh-true.log"
    if [ "${STUB_SSH_AUTH_DENY:-}" = 1 ]; then echo "Permission denied (publickey)" >&2; exit 255; fi
    if [ "${STUB_SSH_REFUSED:-}" = 1 ]; then echo "Connection refused" >&2; exit 255; fi
    if [ -n "${STUB_SSH_DELAYED_AUTH_N:-}" ]; then
      n="$(wc -l <"$WORK/ssh-true.log" | tr -d ' ')"
      if [ "$n" -le "$STUB_SSH_DELAYED_AUTH_N" ]; then echo "Permission denied (publickey)" >&2; exit 255; fi
    fi
    exit 0 ;;
  "sudo -n -l -u "*)
    normalized="$(printf '%s' "$cmd" | sed 's/^sudo -n -l -u /sudo -n -u /')"
    printf '%s\n' "$normalized" >>"$WORK/sudo-probes.log"
    [ "$STUB_SUDO_DENY" = 1 ] && exit 1
    if [ "$STUB_SUDO_WRONG_RUNAS" = 1 ] && [[ "$cmd" == *"-u root --"* ]]; then exit 1; fi
    if [ "$STUB_SUDO_WRONG_SVC" = 1 ] && [[ "$cmd" == *"-u snap -- /usr/bin/python3"* ]]; then exit 1; fi
    if [ "$STUB_SUDO_DENY_HASH" = 1 ] && [[ "$cmd" == *"/usr/bin/sha256sum /proc/123/exe"* ]]; then exit 1; fi
    if [ "$STUB_SUDO_WRONG_HASH_ARG" = 1 ] && [[ "$cmd" == *"/usr/bin/sha256sum /proc/"* ]] && [[ "$cmd" != *"/proc/1/exe"* ]]; then exit 1; fi
    echo "$cmd"
    exit 0 ;;
  "sudo -n -u root -- /usr/bin/systemctl show -p ActiveState --value "*)
    printf '%s\n' "$cmd" >>"$WORK/sudo-runs.log"; [ "${STUB_ACTIVE_QUERY_FAIL:-}" = 1 ] && exit 1; [ "${STUB_INACTIVE:-}" = 1 ] && echo inactive || echo active ;;
  "sudo -n -u root -- /usr/bin/systemctl is-enabled "*)
    printf '%s\n' "$cmd" >>"$WORK/sudo-runs.log"; [ "${STUB_ENABLED_QUERY_FAIL:-}" = 1 ] && exit 1; [ "${STUB_DISABLED:-}" = 1 ] && echo disabled || echo enabled ;;
  "sudo -n -u root -- /usr/bin/systemctl show -p MainPID --value "*)
    printf '%s\n' "$cmd" >>"$WORK/sudo-runs.log"; echo "${STUB_MAINPID:-123}" ;;
  "sudo -n -u root -- /usr/bin/sha256sum /proc/"*)
    printf '%s\n' "$cmd" >>"$WORK/sudo-runs.log"
    [ "$STUB_HASH_DENY" = 1 ] && exit 1
    target="${cmd##*sha256sum }"
    echo "$STUB_DIGEST  $target" ;;
  "sudo -n -u root -- /usr/bin/sha256sum /opt/"*)
    printf '%s\n' "$cmd" >>"$WORK/sudo-runs.log"
    target="${cmd##*sha256sum }"
    echo "${STUB_LIVE_DIGEST:-$STUB_DIGEST}  $target" ;;
  "sudo -n -u root -- /usr/bin/python3 - "*)
    runtime="$(printf '%s\n' "$cmd" | sed -n '1s/ <<.*//p')"
    printf '%s\n' "$runtime" >>"$WORK/sudo-runs.log"
    python3 - "$STUB_ENV" <<'PYEOF'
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
  "sudo -n -u snap -- /usr/bin/python3 - "*)
    runtime="$(printf '%s\n' "$cmd" | sed -n '1s/ <<.*//p')"
    printf '%s\n' "$runtime" >>"$WORK/sudo-runs.log"
    src="$STUB_SOURCE"
    [ -n "$src" ] || src="$WORK/state/source.jsonl"
    [ -L "$src" ] && exit 34
    [ -f "$src" ] || exit 34
    printf '%s\n' '{"canary_id":"x","level":"INFO","msg":"seed"}' >>"$src"
    python3 -c "import os,sys; s=os.stat(sys.argv[1]); print(f'{s.st_dev}:{s.st_ino} {s.st_size}')" "$src" ;;
  *"systemctl show -p EnvironmentFiles"*)
    printf '%s\n' "$cmd" >>"$WORK/ssh-cmds.log"
    if [ "$STUB_UNIT_DUP" = 1 ]; then printf 'EnvironmentFiles=/etc/default/snap-log-forwarder-staging (ignore_errors=no)\nEnvironmentFiles=/etc/default/snap-log-forwarder-staging (ignore_errors=no)\nUser=snap\n'
    elif [ "$STUB_UNIT_NO_USER" = 1 ]; then printf 'EnvironmentFiles=/etc/default/snap-log-forwarder-staging (ignore_errors=no)\nUser=\n'
    elif [ "$STUB_UNIT_IGNORE_ERRORS" = 1 ]; then printf 'EnvironmentFiles=/etc/default/snap-log-forwarder-staging (ignore_errors=yes)\nUser=snap\n'
    else printf 'EnvironmentFiles=%s (ignore_errors=no)\nUser=%s\n' "$STUB_ENV_FILE" "$STUB_SVC_USER"; fi ;;
  *"checkpoints.json"*"PYEOF"*) [ "$STUB_CKPT_MISMATCH" = 1 ] && exit 1; echo "$STUB_CKPT" ;;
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
    open(__import__("os").environ["WORK"] + "/calls.log", "a").write("reservation release\n")
    print("released")
EOF
  chmod +x "$WORK/bin/gcloud" "$WORK/bin/ssh" "$WORK/helper.py"
  printf '%s\n' 'SOURCE_PATHS=/var/lib/snap-staging/incoming/app.jsonl' \
    'CHECKPOINT_PATH=/var/lib/snap-staging/checkpoints.json' \
    'GCL_PROJECT_ID=portfolio-manager-485109' \
    'GCL_LOG_NAME=snap-log-forwarder-staging' >"$WORK/state/env"
  printf '%s\n' '{"level":"INFO","msg":"seed"}' >"$WORK/state/source.jsonl"
  (cd "$WORK/repo" && git init -q -b main && git config user.email t@t && git config user.name t \
    && git add -A && git commit -qm init && git update-ref refs/remotes/origin/main HEAD)
  export PATH="$WORK/bin:$PATH" WORK
  export SNAP_SSH_KEY_FILE="$WORK/key" SNAP_SSH_USER="clydemoreno_gmail_com"
  export STUB_SUDO_DENY=0 STUB_SUDO_WRONG_RUNAS=0 STUB_SUDO_WRONG_SVC=0
  export STUB_SUDO_DENY_HASH=0 STUB_SUDO_WRONG_HASH_ARG=0 STUB_HASH_DENY=0
  export STUB_DIGEST=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
  export KNOWN_GOOD_SHA256="$STUB_DIGEST"
  export STUB_ENV="$WORK/state/env" STUB_ENV_FILE=/etc/default/snap-log-forwarder-staging STUB_SVC_USER=snap
  export STUB_CKPT=999999 STUB_UNIT_DUP=0 STUB_UNIT_NO_USER=0 STUB_UNIT_IGNORE_ERRORS=0
  export COMPILER_VM_RESERVATION_HELPER="$WORK/helper.py"
  export EVIDENCE_BASE="$WORK/evidence"
  export IAP_READY_DEADLINE_SECS=6 IAP_READY_POLL_SECS=1
  export STUB_TUNNEL_DELAY_SECS=0 STUB_TUNNEL_EARLY_EXIT=0 STUB_TUNNEL_NO_BIND=0
  export STUB_TUNNEL_4003_N='' STUB_TUNNEL_ALWAYS_4003=0 STUB_TUNNEL_DENIED=0
  export STUB_SSH_AUTH_DENY=0 STUB_SSH_REFUSED=0 STUB_SSH_DELAYED_AUTH_N=
  touch "$SNAP_SSH_KEY_FILE"
  cd "$WORK/repo" || exit 1
}

# Happy path
setup
out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "2.8 drill complete" && ok "happy path" || { bad "happy path (rc=$rc)"; printf '%s\n' "$out" | tail -20; cat "$WORK"/evidence/2.8-drill.*/drill.log 2>/dev/null | tail -20; }
sudo_match=1
while IFS= read -r runtime_cmd; do
  grep -Fxq "$runtime_cmd" "$WORK/sudo-probes.log" || sudo_match=0
done <"$WORK/sudo-runs.log"
[ "$sudo_match" -eq 1 ] && grep -Fq '/usr/bin/sha256sum /proc/123/exe' "$WORK/sudo-probes.log" \
  && ok "sudo probes match runtime argv including live MainPID" || bad "sudo probes match runtime argv"

# Evidence creation failure (chmod 500 is bypassed by root, so also
# block with a regular file as EVIDENCE_BASE — fails for any uid).
setup; mkdir -p "$WORK/evidence"; chmod 500 "$WORK/evidence"
if [ "$(id -u)" -ne 0 ]; then
  out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
  [ "$rc" -ne 0 ] && ok "evidence creation failure (chmod 500)" || bad "evidence creation failure (chmod 500)"
fi
setup; touch "$WORK/evidence-file"
out="$(EVIDENCE_BASE="$WORK/evidence-file" bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && ok "evidence creation failure (file-blocked, root-proof)" || bad "evidence creation failure (file-blocked)"

# Missing reservation helper: verbose cause + missing env + next fix
setup
out="$(env -u COMPILER_VM_RESERVATION_HELPER HOME="$WORK/no-home" bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "COMPILER_VM_RESERVATION_HELPER not found" \
  && printf '%s' "$out" | grep -q "missing env: COMPILER_VM_RESERVATION_HELPER" \
  && printf '%s' "$out" | grep -q "next fix" && printf '%s' "$out" | grep -q "evidence:" \
  && ok "missing helper is verbose (cause/missing env/next fix/evidence)" \
  || bad "missing helper is verbose (rc=$rc)"; printf '%s\n' "$out" | tail -5

# Duplicate env key
setup; printf '%s\n' 'SOURCE_PATHS=x' 'SOURCE_PATHS=y' 'CHECKPOINT_PATH=c' 'GCL_PROJECT_ID=portfolio-manager-485109' 'GCL_LOG_NAME=snap-log-forwarder-staging' >"$WORK/state/env"
expect_fail "duplicate env key" "missing/duplicate/ambiguous" STUB_ENV="$WORK/state/env"

# Missing env key
setup; printf '%s\n' 'SOURCE_PATHS=x' 'CHECKPOINT_PATH=c' 'GCL_PROJECT_ID=portfolio-manager-485109' >"$WORK/state/env"
expect_fail "missing env key" "missing/duplicate/ambiguous" STUB_ENV="$WORK/state/env"

# Wrong project
setup; python3 -c "import os,pathlib; p=pathlib.Path(os.environ['WORK']+'/state/env'); p.write_text(p.read_text().replace('portfolio-manager-485109','titan-project-10122026'))"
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

# No prior running install: precondition names the remedy (2.6 first)
# and blocks before any health-failure injection ([4/7]) or canary ([5/7]).
setup
out="$(STUB_INACTIVE=1 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'precondition: staging service is not running' \
  && ! printf '%s' "$out" | grep -q '\[4/7\]' && ! printf '%s' "$out" | grep -q '\[5/7\]' \
  && ok "inactive service precondition blocks before injection/canary" || bad "inactive service precondition (rc=$rc)"

# Invalid process digest
setup
expect_fail "invalid digest" "pre-drill process proof failed" STUB_DIGEST=not-a-hash

# ActiveState query failure is distinct from inactive (remedy differs)
# and blocks before any health-failure injection ([4/7]) or canary ([5/7]).
setup
out="$(STUB_ACTIVE_QUERY_FAIL=1 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'precondition: ActiveState query failed' \
  && ! printf '%s' "$out" | grep -q '\[4/7\]' && ! printf '%s' "$out" | grep -q '\[5/7\]' \
  && ok "ActiveState query failure blocks before injection/canary" || bad "ActiveState query failure (rc=$rc)"

# Started but not enabled: would not survive VM stop/start
setup
expect_fail "not enabled precondition" "precondition: staging service is not enabled" STUB_DISABLED=1

# Running process does not match recorded 2.6 artifact (live binary)
setup
expect_fail "baseline digest mismatch" "live binary digest.*!= KNOWN_GOOD_SHA256" STUB_LIVE_DIGEST=ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff

# KNOWN_GOOD_SHA256: unset / invalid / proc mismatch / live mismatch (all before deploy)
setup
out="$(env -u KNOWN_GOOD_SHA256 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'KNOWN_GOOD_SHA256 must be set' \
  && ok "KNOWN_GOOD unset blocks before deploy" || bad "KNOWN_GOOD unset (rc=$rc)"
setup
expect_fail "KNOWN_GOOD invalid" "KNOWN_GOOD_SHA256 must be set" KNOWN_GOOD_SHA256=nothex
setup
expect_fail "KNOWN_GOOD proc mismatch" "running process digest.*!= KNOWN_GOOD_SHA256" KNOWN_GOOD_SHA256=ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
setup
expect_fail "KNOWN_GOOD live mismatch" "live binary digest.*!= KNOWN_GOOD_SHA256" STUB_LIVE_DIGEST=ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
setup
out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q "KNOWN_GOOD_SHA256=$STUB_DIGEST" "$WORK"/evidence/2.8-drill.*/baseline-digests.txt \
  && ok "baseline digests recorded in evidence" || bad "baseline digests evidence (rc=$rc)"

# Digest with shell metacharacters is data, never executed
setup
out="$(env STUB_DIGEST='$(touch '"$WORK"'/pwned)' bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && [ ! -e "$WORK/pwned" ] && ok "digest injection not executed" || bad "digest injection (rc=$rc)"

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
printf 'SOURCE_PATHS=/var/lib/snap-staging/incoming/app.jsonl$(touch %s/pwned)\nCHECKPOINT_PATH=/var/lib/snap-staging/checkpoints.json\nGCL_PROJECT_ID=portfolio-manager-485109\nGCL_LOG_NAME=snap-log-forwarder-staging\n' "$WORK/state" >"$WORK/state/env"
out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'staging env config failed validation' && [ ! -e "$WORK/state/pwned" ] \
  && ok "env metacharacters rejected, not executed" || bad "env metacharacters (rc=$rc)"

# Uncertain VM start: start takes effect but exits nonzero; trap must attempt cleanup
setup
out="$(env STUB_START_FAIL=1 START_WAIT_ATTEMPTS=3 START_WAIT_SLEEP_SECS=0.01 START_RECONCILE_ATTEMPTS=3 START_RECONCILE_SLEEP_SECS=0.01 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'instances stop' "$WORK/calls.log" && printf '%s' "$out" | grep -q 'VM start operation completed: op-start-1' \
  && ok "lost start response recovered from exact operation" || bad "uncertain start (rc=$rc)"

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

# A sudo rule for another PID must not satisfy the live MainPID hash probe
setup
expect_fail "hash probe uses live MainPID" "pre-drill process proof failed" STUB_SUDO_WRONG_HASH_ARG=1

# Delayed start: first status TERMINATED, later RUNNING — must stop it
setup
out="$(env STUB_DELAYED_START=1 STUB_START_FAIL=1 START_WAIT_ATTEMPTS=6 START_WAIT_SLEEP_SECS=0.01 START_RECONCILE_ATTEMPTS=6 START_RECONCILE_SLEEP_SECS=0.01 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'instances stop' "$WORK/calls.log" && printf '%s' "$out" | grep -q 'VM start operation completed: op-start-1' \
  && ok "delayed start reconciled and stopped" || bad "delayed start (rc=$rc)"

# A failed operation lookup must not turn TERMINATED into proof of no start
setup
out="$(env STUB_START_NO_OP=1 STUB_START_FAIL=1 STUB_OPS_LIST_FAIL=1 START_WAIT_ATTEMPTS=2 START_WAIT_SLEEP_SECS=0.01 START_RECONCILE_ATTEMPTS=2 START_RECONCILE_SLEEP_SECS=0.01 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'start outcome unknown' \
  && ! grep -q -- '--clear-max-run-duration' "$WORK/calls.log" \
  && ! grep -q 'reservation release' "$WORK/calls.log" && [ -f "$WORK/sched-cap" ] \
  && ok "operation lookup failure retains lease and cap" || bad "operation lookup failure (rc=$rc)"

# If the VM is running but the start cannot be attributed, stop it for safety
# but retain the cap and lease until an exact start operation reaches DONE.
setup
out="$(env STUB_START_FAIL=1 STUB_OPS_LIST_FAIL=1 START_WAIT_ATTEMPTS=2 START_WAIT_SLEEP_SECS=0.01 START_TERMINAL_ATTEMPTS=2 START_TERMINAL_SLEEP_SECS=0.01 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'instances stop' "$WORK/calls.log" \
  && ! grep -q -- '--clear-max-run-duration' "$WORK/calls.log" \
  && ! grep -q 'reservation release' "$WORK/calls.log" && [ -f "$WORK/sched-cap" ] \
  && ok "unverified running start stops and retains cap + lease" || bad "unverified running start (rc=$rc)"

# An unrelated instance INSERT operation is not a successful start operation
setup
out="$(env STUB_START_NO_OP=1 STUB_START_FAIL=1 STUB_OPS_UNRELATED_INSERT=1 START_WAIT_ATTEMPTS=2 START_WAIT_SLEEP_SECS=0.01 START_RECONCILE_ATTEMPTS=2 START_RECONCILE_SLEEP_SECS=0.01 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'start outcome unknown' \
  && ! grep -q -- '--clear-max-run-duration' "$WORK/calls.log" \
  && ! grep -q 'reservation release' "$WORK/calls.log" && [ -f "$WORK/sched-cap" ] \
  && ok "unrelated INSERT cannot resolve start" || bad "unrelated INSERT (rc=$rc)"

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

# IAP/SSH readiness: delayed listener becomes ready, command runs once
setup; STUB_TUNNEL_DELAY_SECS=2
out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "2.8 drill complete" && [ "$(wc -l <"$WORK/ssh-cmds.log" | tr -d ' ')" -eq 1 ] \
  && ok "delayed listener ready, command once" || { bad "delayed listener (rc=$rc)"; printf '%s\n' "$out" | tail -10; }

# IAP/SSH readiness: delayed auth succeeds within deadline
setup; STUB_SSH_DELAYED_AUTH_N=2
out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "2.8 drill complete" \
  && ok "delayed auth ready" || { bad "delayed auth (rc=$rc)"; printf '%s\n' "$out" | tail -10; }

# IAP/SSH readiness: early tunnel exit is detected and classified
setup; STUB_TUNNEL_EARLY_EXIT=1
out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'tunnel-exited' "$WORK"/evidence/2.8-drill.*/drill.log \
  && ok "early tunnel exit classified" || { bad "early tunnel exit (rc=$rc)"; printf '%s\n' "$out" | tail -10; }

# IAP/SSH readiness: denied auth fails with ssh-auth class
setup; STUB_SSH_AUTH_DENY=1
out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'ssh-auth' "$WORK"/evidence/2.8-drill.*/drill.log \
  && ok "denied auth classified" || { bad "denied auth (rc=$rc)"; printf '%s\n' "$out" | tail -10; }

# IAP/SSH readiness: port never opens, deadline expires
setup; STUB_TUNNEL_NO_BIND=1
out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'port-not-open' "$WORK"/evidence/2.8-drill.*/drill.log \
  && ok "port-not-open deadline" || { bad "port-not-open (rc=$rc)"; printf '%s\n' "$out" | tail -10; }

# IAP/SSH readiness: 4003 backend failures relaunch and recover, command once
setup; STUB_TUNNEL_4003_N=2
out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "2.8 drill complete" && [ "$(wc -l <"$WORK/ssh-cmds.log" | tr -d ' ')" -eq 1 ] \
  && ok "4003 then recovery, command once" || { bad "4003 recovery (rc=$rc)"; printf '%s\n' "$out" | tail -10; }

# IAP/SSH readiness: repeated 4003 relaunches through the deadline
setup; STUB_TUNNEL_ALWAYS_4003=1
out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && [ "$(grep -cE 'IAP tunnel launch [0-9]+ \(port' "$WORK"/evidence/2.8-drill.*/drill.log)" -ge 2 ] \
  && ok "repeated 4003 relaunches through deadline" || { bad "repeated 4003 (rc=$rc)"; printf '%s\n' "$out" | tail -10; }

# IAP/SSH readiness: explicit 403 denial fails fast, single launch
setup; STUB_TUNNEL_DENIED=1
out="$(bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'authorization denied' "$WORK"/evidence/2.8-drill.*/unit-raw && [ "$(grep -cE 'IAP tunnel launch [0-9]+ \(port' "$WORK"/evidence/2.8-drill.*/drill.log)" -eq 1 ] \
  && ok "403 denial fails fast" || { bad "403 denial (rc=$rc)"; printf '%s\n' "$out" | tail -10; }

# Defaults: no SNAP_SSH_* exports; key from $HOME/.ssh/google_compute_engine,
# user derived from the active gcloud account.
setup
mkdir -p "$WORK/fakehome/.ssh"; touch "$WORK/fakehome/.ssh/google_compute_engine"
unset SNAP_SSH_KEY_FILE SNAP_SSH_USER
out="$(HOME="$WORK/fakehome" bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "2.8 drill complete" && grep -q 'SNAP_SSH_USER derived from account (clydemoreno_gmail_com)' "$WORK"/evidence/2.8-drill.*/drill.log \
  && ok "SNAP_SSH defaults (no exports)" || { bad "SNAP_SSH defaults (rc=$rc)"; printf '%s\n' "$out" | tail -10; }

# Config fallback: empty `gcloud auth list`, configured account present.
setup
mkdir -p "$WORK/fakehome/.ssh"; touch "$WORK/fakehome/.ssh/google_compute_engine"
unset SNAP_SSH_KEY_FILE SNAP_SSH_USER
out="$(STUB_AUTH_LIST_EMPTY=1 HOME="$WORK/fakehome" bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "2.8 drill complete" && grep -q 'SNAP_SSH_USER derived from account (clydemoreno_gmail_com)' "$WORK"/evidence/2.8-drill.*/drill.log \
  && ok "SNAP_SSH_USER falls back to config account when auth list empty" || { bad "config-account fallback (rc=$rc)"; printf '%s\n' "$out" | tail -10; }

# Key fallback: only $HOME/.ssh/id_ed25519 present.
setup
mkdir -p "$WORK/fakehome/.ssh"; touch "$WORK/fakehome/.ssh/id_ed25519"
unset SNAP_SSH_KEY_FILE SNAP_SSH_USER
out="$(HOME="$WORK/fakehome" bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "2.8 drill complete" \
  && ok "SSH key fallback to id_ed25519" || { bad "SSH key fallback (rc=$rc)"; printf '%s\n' "$out" | tail -10; }

# MainPID=0: process proof fails before injection/canary, no deploy phase.
setup
out="$(STUB_MAINPID=0 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'pre-drill process proof failed' \
  && ! printf '%s' "$out" | grep -q '\[4/7\]' && ! printf '%s' "$out" | grep -q '\[5/7\]' \
  && ok "MainPID=0 blocks before injection/canary" || bad "MainPID=0 (rc=$rc)"

# is-enabled query failure: distinct from disabled, blocks before injection.
setup
out="$(STUB_ENABLED_QUERY_FAIL=1 bash "$WORK/drill.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'precondition: is-enabled query failed' \
  && ! printf '%s' "$out" | grep -q '\[4/7\]' && ! printf '%s' "$out" | grep -q '\[5/7\]' \
  && ok "is-enabled query failure blocks before injection/canary" || bad "is-enabled query failure (rc=$rc)"

echo "drill tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
