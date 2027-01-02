#!/usr/bin/env bash
# Focused tests for the Cloud Shell orchestration wrapper.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$HERE/../.." && pwd)"
SCRIPT="$REPO_DIR/deploy/cloud-shell-deploy.sh"
PASS=0
FAILS=0

check_failure() {
  local expected="$1" message="$2"
  shift 2
  if "$@" >"$TEST_ROOT/out" 2>&1; then
    echo "FAIL $message: command unexpectedly succeeded" >&2
    FAILS=$((FAILS + 1)); return 1
  fi
  if ! grep -Fq -- "$expected" "$TEST_ROOT/out"; then
    echo "FAIL $message: expected '$expected'" >&2
    cat "$TEST_ROOT/out" >&2
    FAILS=$((FAILS + 1)); return 1
  fi
  PASS=$((PASS + 1))
  echo "ok $message"
}

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT
printf 'dummy-test-key\n' >"$TEST_ROOT/gate-key"
# Explicit SSH user: the scripts must not guess it from the account email.
export SNAP_SSH_USER=operator
FULL_SHA="$(git -C "$REPO_DIR" rev-parse origin/main)"

grep -Fq -- '--max-run-duration="${STAGING_AUTO_STOP_SECS}s"' "$SCRIPT" \
  && grep -Fq -- '--instance-termination-action=STOP' "$SCRIPT" \
  && grep -Fq -- '--clear-instance-termination-action' "$SCRIPT" \
  && echo "ok independent GCE STOP cap is present" \
  || { echo "FAIL independent GCE STOP cap absent" >&2; FAILS=$((FAILS + 1)); }

check_failure "--environment is required" \
  "missing environment fails" \
  "$SCRIPT" --sha "$FULL_SHA" || true
check_failure "--sha must be a full 40-character" \
  "short SHA fails" \
  "$SCRIPT" --sha abc --environment staging --dry-run-only || true
check_failure "production requires --confirm-production" \
  "live production confirmation gate fails closed" \
  env SNAP_SSH_KEY_FILE="$TEST_ROOT/gate-key" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  "$SCRIPT" --sha "$FULL_SHA" --environment production || true
check_failure "SNAP_DEPLOY_EVIDENCE_BUCKET is required" \
  "live deployment requires durable evidence" \
  env SNAP_SSH_KEY_FILE="$TEST_ROOT/gate-key" SNAP_DEPLOY_EVIDENCE_BUCKET="" \
  "$SCRIPT" --sha "$FULL_SHA" --environment staging || true

# Key default: with SNAP_SSH_KEY_FILE unset and only
# $HOME/.ssh/google_compute_engine present, key resolution must
# succeed (the script then fails later, not on the key).
mkdir -p "$TEST_ROOT/fakehome/.ssh"; touch "$TEST_ROOT/fakehome/.ssh/google_compute_engine"
env -u SNAP_SSH_KEY_FILE HOME="$TEST_ROOT/fakehome" "$SCRIPT" --sha "$FULL_SHA" --environment staging --dry-run-only >"$TEST_ROOT/key-default.out" 2>&1 || true
if grep -Fq "no readable pre-authorized SSH key" "$TEST_ROOT/key-default.out"; then
  echo "FAIL key default: google_compute_engine-only HOME rejected" >&2; FAILS=$((FAILS + 1))
else
  PASS=$((PASS + 1)); echo "ok key default falls back to google_compute_engine"
fi
# Neither key present: must fail with both paths listed.
env -u SNAP_SSH_KEY_FILE HOME="$TEST_ROOT/emptyhome" "$SCRIPT" --sha "$FULL_SHA" --environment staging --dry-run-only >"$TEST_ROOT/key-none.out" 2>&1 || true
if grep -Fq "no readable pre-authorized SSH key" "$TEST_ROOT/key-none.out" && grep -Fq 'google_compute_engine' "$TEST_ROOT/key-none.out" && grep -Fq 'id_ed25519' "$TEST_ROOT/key-none.out"; then
  PASS=$((PASS + 1)); echo "ok missing key error lists both candidate paths"
else
  echo "FAIL missing key error does not list both paths" >&2; cat "$TEST_ROOT/key-none.out" >&2; FAILS=$((FAILS + 1))
fi

STUB="$TEST_ROOT/bin"
mkdir -p "$STUB"
cat >"$STUB/uname" <<'EOF'
#!/usr/bin/env bash
case "$1" in -m) echo x86_64 ;; *) echo Linux ;; esac
EOF
chmod +x "$STUB/uname"
cat >"$STUB/gcloud" <<'EOF'
#!/usr/bin/env bash
set -e
printf '%s\n' "$*" >> "$TEST_ROOT/gcloud-calls"
printf 'gcloud %s\n' "$*" >>"$TEST_ROOT/events"
case "$*" in
  "auth list "*) echo operator@example.com ;;
  "config get-value project") echo portfolio-manager-485109 ;;
  "compute instances describe "*)
    if printf '%s\n' "$*" | grep -Fq 'json(scheduling)'; then
      if [ -f "$TEST_ROOT/stop-cap-armed" ]; then
        echo '{"scheduling":{"maxRunDuration":{"seconds":"900","nanos":0},"instanceTerminationAction":"STOP"}}'
      else
        echo '{"scheduling":{}}'
      fi
      exit 0
    fi
    if [ -f "$TEST_ROOT/stopped" ]; then
      if [ "${FAKE_STOP_NEVER:-0}" = 1 ]; then echo "describe-status:RUNNING" >>"$TEST_ROOT/events"; echo RUNNING; exit 0; fi
      if [ "${FAKE_STOP_POLL:-0}" = 1 ]; then
        _n=$(cat "$TEST_ROOT/describe-count" 2>/dev/null || echo 0); _n=$((_n + 1))
        printf '%s' "$_n" > "$TEST_ROOT/describe-count"
        if [ "$_n" -lt 2 ]; then echo "describe-status:RUNNING" >>"$TEST_ROOT/events"; echo RUNNING; else echo "describe-status:TERMINATED" >>"$TEST_ROOT/events"; echo TERMINATED; fi
        exit 0
      fi
    fi
    echo "${FAKE_VM_STATUS:-RUNNING}" ;;
  "compute instances set-scheduling "*)
    if printf '%s\n' "$*" | grep -Fq -- '--clear-max-run-duration'; then
      rm -f "$TEST_ROOT/stop-cap-armed"
    elif printf '%s\n' "$*" | grep -Fq -- '--max-run-duration=900s'; then
      touch "$TEST_ROOT/stop-cap-armed"
    fi
    exit 0 ;;
  "compute instances start "*) [ "${FAKE_START_FAIL:-0}" = 0 ] ;;
  "compute instances stop "*) touch "$TEST_ROOT/stopped"; exit 0 ;;
  "storage cp "*) exit 0 ;;
  "logging read "*) echo "2026-12-22T00:00:00Z" ;;
  "config get-value account") echo operator@example.com ;;
  "compute start-iap-tunnel "*)
    # Simulate a listening tunnel on the requested local port so the
    # wrapper's readiness probe succeeds; the ssh stub answers.
    _port=""
    for _arg in "$@"; do
      case "$_arg" in --local-host-port=127.0.0.1:*) _port="${_arg##*:}" ;; esac
    done
    python3 -c 'import socket, sys, time; s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(1); time.sleep(60)' "$_port" >/dev/null 2>&1 &
    ;;
  *) exit 1 ;;
esac
EOF
cat >"$STUB/ssh" <<'EOF'
#!/usr/bin/env bash
set -e
printf '%s\n' "$*" >> "$TEST_ROOT/ssh-calls"
if [ "${FAKE_SSH_FAIL:-0}" = 1 ]; then
  echo "ssh: connect to host 127.0.0.1: Connection reset by peer" >&2
  exit 255
fi
# remote_run sends `bash -s -- <args>` with the script on stdin.
_script_file=""
_remote_args=()
while [ $# -gt 0 ]; do
  case "$1" in
    -s) shift; [ "$1" = "--" ] && shift; _remote_args=("$@"); break ;;
    -i|-o|-p|-P) shift 2 ;;
    -*) shift ;;
    bash\ -s\ --*) eval "set -- $1"; shift 2; [ "$1" = "--" ] && shift; _remote_args=("$@"); break ;;
    *) shift ;;
  esac
done
if [ "${#_remote_args[@]}" -gt 0 ]; then
  _script_file="$(mktemp)"; cat > "$_script_file"
fi
case "$(cat "$_script_file" 2>/dev/null)" in
  *snap-preflight-collector*)
    if [ "${FAKE_PREFLIGHT_BAD:-0}" = 1 ]; then
      _collector='STATE=active
EXEC_PATH=/usr/local/bin/snap-log-forwarder
SIGNAL=2
TIMEOUT=35sec
ENV_FILES=/etc/default/snap-log-forwarder
INSTALL_DIR_EXISTS=no
LOCK_DIR_EXISTS=no
ENV_FILE_LISTED=no
SUDO_WRITABLE=no
CHECKPOINT_PATH=/var/lib/snap-staging/checkpoints.json
CHECKPOINT_META=100:200'
    else
      _collector='STATE=active
EXEC_PATH=/opt/snap-staging/snap-log-forwarder
SIGNAL=2
TIMEOUT=35sec
ENV_FILES=/etc/default/snap-log-forwarder-staging
INSTALL_DIR_EXISTS=yes
LOCK_DIR_EXISTS=yes
ENV_FILE_LISTED=yes
SUDO_WRITABLE=yes
CHECKPOINT_PATH=/var/lib/snap-staging/checkpoints.json
CHECKPOINT_META=100:200'
    fi
    # FAKE_PREFLIGHT_OVERRIDE=KEY=value replaces one collector line, so
    # each check can be failed in isolation. Read from the captured
    # output, never stdin (the live test pipes DEPLOY on stdin).
    if [ -n "${FAKE_PREFLIGHT_OVERRIDE:-}" ]; then
      _override_key="${FAKE_PREFLIGHT_OVERRIDE%%=*}"
      while IFS= read -r _line; do
        case "$_line" in "$_override_key="*) printf '%s\n' "$FAKE_PREFLIGHT_OVERRIDE" ;; *) printf '%s\n' "$_line" ;; esac
      done <<< "$_collector"
    else
      printf '%s\n' "$_collector"
    fi
    ;;
  *systemd-run*) exit 0 ;;
  *mktemp*) echo /tmp/snap-deploy-staging/run.fake ;;
  *bash*) echo "INSTALL_RESULT rollback=none" ;;
  *install.sh*) echo "INSTALL_RESULT rollback=none" ;;
  *MainPID*) printf 'active|123|%s|100:200\n' "$(if command -v sha256sum >/dev/null 2>&1; then sha256sum "$(type -P true)"; else shasum -a 256 "$(type -P true)"; fi | awk '{print $1}')" ;;
  *canary_id*)
    if [ -z "$_script_file" ]; then
      echo "missing canary script on stdin" >&2
      exit 1
    fi
    exec bash -s -- "${_remote_args[@]}" < "$_script_file"
    ;;
  *CHECKPOINT_PATH*) echo '101:201' ;;
  *'rm -rf'*) exit 0 ;;
  *) if [ -n "$_script_file" ]; then exec bash -s -- "${_remote_args[@]}" < "$_script_file"; fi; echo 'active|/opt/snap-staging/snap-log-forwarder|2|35sec' ;;
esac
EOF
cat >"$STUB/sudo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[ "${1:-}" = "-n" ] && shift
case "${1:-}" in
  awk)
    printf '%s\n' "$TEST_ROOT/canary.jsonl"
    ;;
  mkdir)
    shift
    exec mkdir "$@"
    ;;
  tee)
    shift
    exec tee "$@"
    ;;
  *)
    echo "unexpected sudo command: $*" >&2
    exit 1
    ;;
esac
EOF
cat >"$STUB/scp" <<'EOF'
#!/usr/bin/env bash
set -e
printf '%s\n' "$*" >> "$TEST_ROOT/scp-calls"
# Skip option values (-i/-o/-P); first positional is SRC, second is DST.
SRC=""; DST=""
while [ $# -gt 0 ]; do
  case "$1" in
    -i|-o|-P) shift 2 ;;
    -*) shift ;;
    *) if [ -z "$SRC" ]; then SRC="$1"; else DST="$1"; fi; shift ;;
  esac
done
case "$DST" in *:*) REMOTE="${DST#*:}" ;; *) REMOTE="$DST" ;; esac
mkdir -p "$(dirname "$REMOTE")"
cp "$SRC" "$REMOTE"
EOF
cat >"$STUB/cargo" <<'EOF'
#!/usr/bin/env bash
set -e
printf '%s\n' "$*" >> "$TEST_ROOT/cargo-calls"
case "$1" in
  test) exit 0 ;;
  build)
    mkdir -p target/release
    # Minimal ELF64 x86-64 header: `file` reports ELF 64-bit x86-64,
    # which is what make-build-manifest requires (host `true` is Mach-O
    # on macOS, ELF on Linux).
    python3 -c 'import struct,sys; sys.stdout.buffer.write(b"\x7fELF"+bytes([2,1,1,0])+b"\x00"*8+struct.pack("<HHIQQQIHHHHHH",2,62,1,0,0,0,0,64,0,0,0,0,0))' > target/release/snap-log-forwarder
    ;;
  *) exit 1 ;;
esac
EOF
printf '#!/usr/bin/env bash\necho rustc-test\n' >"$STUB/rustc"
chmod +x "$STUB/gcloud" "$STUB/ssh" "$STUB/sudo" "$STUB/scp" "$STUB/cargo" "$STUB/rustc"
# remote_run requires a pre-authorized key file; a dummy suffices for stubs.
printf 'dummy-test-key\n' >"$TEST_ROOT/id_ed25519"
export SNAP_SSH_KEY_FILE="$TEST_ROOT/id_ed25519"

check_failure "remote preflight failed" \
  "production dry-run is exempt from confirmation but still gated by preflight" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" FAKE_PREFLIGHT_BAD=1 \
  SNAP_DEPLOY_EVIDENCE_BUCKET="" "$SCRIPT" --sha "$FULL_SHA" --environment production --dry-run-only || true

# An ssh failure inside remote_run must return to the caller (which dies
# with "remote preflight failed"), not kill the script silently via set -e.
check_failure "remote preflight failed" \
  "ssh failure in remote_run returns to caller instead of silent set -e exit" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" FAKE_SSH_FAIL=1 \
  SNAP_DEPLOY_EVIDENCE_BUCKET="" "$SCRIPT" --sha "$FULL_SHA" --environment staging --preflight-only || true

PATH="$STUB:$PATH" \
TEST_ROOT="$TEST_ROOT" \
SNAP_DEPLOY_EVIDENCE_BUCKET="" \
make -C "$REPO_DIR" -s deploy-cloud-shell \
  SHA="$FULL_SHA" ENVIRONMENT=staging DRY_RUN_ONLY=1 \
  >"$TEST_ROOT/dry-run.out" 2>&1 || { cat "$TEST_ROOT/dry-run.out"; FAILS=$((FAILS + 1)); }

grep -Fq "dry-run-only completed; runtime VM was not changed" "$TEST_ROOT/dry-run.out" || { echo "FAIL grep assertion at line 210" >&2; FAILS=$((FAILS + 1)); }
grep -Fq "dry-run: would transfer" "$TEST_ROOT/dry-run.out" || { echo "FAIL grep assertion at line 212" >&2; FAILS=$((FAILS + 1)); }
grep -Eq '^compute start-iap-tunnel ' "$TEST_ROOT/gcloud-calls" || { echo "FAIL grep assertion" >&2; FAILS=$((FAILS + 1)); }
grep -Eq '^-i ' "$TEST_ROOT/ssh-calls" || { echo "FAIL grep assertion" >&2; FAILS=$((FAILS + 1)); }
! grep -Eq '^compute ssh ' "$TEST_ROOT/gcloud-calls"
! grep -Eq "systemd-run|compute instances (start|stop|set-scheduling)" "$TEST_ROOT/gcloud-calls"
! grep -Eq '^compute scp ' "$TEST_ROOT/gcloud-calls"
PASS=$((PASS + 1))
echo "ok dry-run performs build validation and only read-only IAP preflight"

# Bare path: no SNAP_SSH_USER (and no SNAP_SSH_KEY_FILE) in the
# environment — the fixed constant must be used for ssh.
: >"$TEST_ROOT/ssh-calls"
env -u SNAP_SSH_USER -u SNAP_SSH_KEY_FILE PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" \
  HOME="$TEST_ROOT/fakehome" SNAP_DEPLOY_EVIDENCE_BUCKET="" \
  make -C "$REPO_DIR" -s deploy-cloud-shell \
  SHA="$FULL_SHA" ENVIRONMENT=staging DRY_RUN_ONLY=1 \
  >"$TEST_ROOT/bare-dry-run.out" 2>&1 || { cat "$TEST_ROOT/bare-dry-run.out"; FAILS=$((FAILS + 1)); }
grep -Fq "clydemoreno_gmail_com@127.0.0.1" "$TEST_ROOT/ssh-calls" \
  || { echo "FAIL bare dry-run did not use default SNAP_SSH_USER" >&2; FAILS=$((FAILS + 1)); }
PASS=$((PASS + 1))
echo "ok bare dry-run (no SNAP_SSH_* env) uses clydemoreno_gmail_com"

: >"$TEST_ROOT/gcloud-calls"
: >"$TEST_ROOT/cargo-calls"
env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET="" \
  "$SCRIPT" --sha "$FULL_SHA" --environment staging --preflight-only \
  >"$TEST_ROOT/preflight-only.out" 2>&1 || { cat "$TEST_ROOT/preflight-only.out"; FAILS=$((FAILS + 1)); }
grep -Fq "preflight-only: all checks passed" "$TEST_ROOT/preflight-only.out" || { echo "FAIL grep assertion at line 226" >&2; FAILS=$((FAILS + 1)); }
grep -Fq "preflight: PASS exec_start" "$TEST_ROOT/preflight-only.out" || { echo "FAIL grep assertion at line 227" >&2; FAILS=$((FAILS + 1)); }
grep -Fq "preflight: PASS install_dir" "$TEST_ROOT/preflight-only.out" || { echo "FAIL grep assertion at line 228" >&2; FAILS=$((FAILS + 1)); }
! grep -Eq "systemd-run|compute instances (start|stop|set-scheduling)|compute scp" "$TEST_ROOT/gcloud-calls"
[ ! -s "$TEST_ROOT/cargo-calls" ] || { echo "FAIL cargo-calls not empty" >&2; FAILS=$((FAILS + 1)); }
PASS=$((PASS + 1))
echo "ok preflight-only passes without build, transfer, or VM lifecycle"

# Host gates: live deploys require Linux/x86_64 (amd64 artifact), but
# --preflight-only and --dry-run-only build nothing, so they may run on
# an arm64 host. Stub uname to Linux/aarch64 and prove both directions.
ARM64_STUB="$TEST_ROOT/arm64-bin"
mkdir -p "$ARM64_STUB"
cat >"$ARM64_STUB/uname" <<'EOF'
#!/usr/bin/env bash
case "$1" in -m) echo aarch64 ;; *) echo Linux ;; esac
EOF
chmod +x "$ARM64_STUB/uname"
check_failure "live deployment requires x86_64 or an approved prebuilt Linux artifact" \
  "live deploy still requires x86_64 on an arm64 host" \
  env PATH="$ARM64_STUB:$STUB:$PATH" TEST_ROOT="$TEST_ROOT" \
  SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket "$SCRIPT" --sha "$FULL_SHA" --environment staging || true
env PATH="$ARM64_STUB:$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET="" \
  "$SCRIPT" --sha "$FULL_SHA" --environment staging --preflight-only \
  >"$TEST_ROOT/preflight-arm64.out" 2>&1 || { cat "$TEST_ROOT/preflight-arm64.out"; FAILS=$((FAILS + 1)); }
grep -Fq "preflight-only: all checks passed" "$TEST_ROOT/preflight-arm64.out" || { echo "FAIL grep assertion at line 251" >&2; FAILS=$((FAILS + 1)); }
PASS=$((PASS + 1))
echo "ok preflight-only runs on an arm64 host"

: >"$TEST_ROOT/gcloud-calls"
check_failure "preflight-only: FAILED" \
  "preflight-only reports each failing check and exits non-zero" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" FAKE_PREFLIGHT_BAD=1 \
  SNAP_DEPLOY_EVIDENCE_BUCKET="" "$SCRIPT" --sha "$FULL_SHA" --environment staging --preflight-only || true
grep -Fq "preflight: FAIL exec_start" "$TEST_ROOT/out" || { echo "FAIL grep assertion at line 260" >&2; FAILS=$((FAILS + 1)); }
grep -Fq "preflight: FAIL install_dir" "$TEST_ROOT/out" || { echo "FAIL grep assertion at line 261" >&2; FAILS=$((FAILS + 1)); }
grep -Fq "preflight: FAIL lock_dir" "$TEST_ROOT/out" || { echo "FAIL grep assertion at line 262" >&2; FAILS=$((FAILS + 1)); }
! grep -Eq "systemd-run|compute instances (start|stop|set-scheduling)|compute scp" "$TEST_ROOT/gcloud-calls"
PASS=$((PASS + 1))
echo "ok preflight-only failure names every failing check"

# --preflight-only is read-only even when an evidence bucket is set:
# evidence stays local and no key-publishing `gcloud compute ssh` runs.
: >"$TEST_ROOT/gcloud-calls"
env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  "$SCRIPT" --sha "$FULL_SHA" --environment staging --preflight-only \
  >"$TEST_ROOT/preflight-only-bucket.out" 2>&1 || { cat "$TEST_ROOT/preflight-only-bucket.out"; FAILS=$((FAILS + 1)); }
grep -Fq "preflight-only: all checks passed" "$TEST_ROOT/preflight-only-bucket.out" || { echo "FAIL grep assertion at line 273" >&2; FAILS=$((FAILS + 1)); }
! grep -Eq '^storage cp ' "$TEST_ROOT/gcloud-calls"
! grep -Eq '^compute ssh ' "$TEST_ROOT/gcloud-calls"
grep -Eq '^compute start-iap-tunnel ' "$TEST_ROOT/gcloud-calls" || { echo "FAIL grep assertion" >&2; FAILS=$((FAILS + 1)); }
grep -Fq "IdentitiesOnly=yes" "$TEST_ROOT/ssh-calls" || { echo "FAIL grep assertion at line 277" >&2; FAILS=$((FAILS + 1)); }
grep -Fq "HostKeyAlias=portfolio-manager-485109-us-central1-a-titan-compiler-vm" "$TEST_ROOT/ssh-calls" || { echo "FAIL grep assertion at line 278" >&2; FAILS=$((FAILS + 1)); }
grep -Fq "operator@127.0.0.1" "$TEST_ROOT/ssh-calls" || { echo "FAIL grep assertion at line 279" >&2; FAILS=$((FAILS + 1)); }
PASS=$((PASS + 1))
echo "ok preflight-only uses explicit SSH user and stable HostKeyAlias"

: >"$TEST_ROOT/ssh-calls"
env -u SNAP_SSH_USER PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" \
  SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  "$SCRIPT" --sha "$FULL_SHA" --environment staging --preflight-only \
  >"$TEST_ROOT/preflight-derived-user.out" 2>&1 \
  || { cat "$TEST_ROOT/preflight-derived-user.out"; FAILS=$((FAILS + 1)); }
grep -Fq "clydemoreno_gmail_com@127.0.0.1" "$TEST_ROOT/ssh-calls" || { echo "FAIL grep assertion at line 290" >&2; FAILS=$((FAILS + 1)); }
PASS=$((PASS + 1))
echo "ok preflight-only defaults SNAP_SSH_USER to the fixed constant"

: >"$TEST_ROOT/gcloud-calls"
check_failure "preflight-only: FAILED" \
  "preflight-only failure with evidence bucket uploads nothing" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" FAKE_PREFLIGHT_BAD=1 \
  SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket "$SCRIPT" --sha "$FULL_SHA" --environment staging --preflight-only || true
! grep -Eq '^storage cp ' "$TEST_ROOT/gcloud-calls"
PASS=$((PASS + 1))
echo "ok preflight-only failure with evidence bucket uploads nothing"

# Each check fails in isolation: exactly that check reports FAIL, the run
# exits non-zero, and no build/transfer/VM lifecycle happens.
for spec in \
  "install_dir:INSTALL_DIR_EXISTS=no" \
  "lock_dir:LOCK_DIR_EXISTS=no" \
  "exec_start:EXEC_PATH=/usr/local/bin/snap-log-forwarder" \
  "environment_file:ENV_FILE_LISTED=no" \
  "kill_signal:SIGNAL=TERM" \
  "stop_timeout:TIMEOUT=0" \
  "sudo_writable:SUDO_WRITABLE=no"; do
  check_name="${spec%%:*}"
  : >"$TEST_ROOT/gcloud-calls"
  : >"$TEST_ROOT/cargo-calls"
  check_failure "preflight: FAIL $check_name" \
    "preflight-only fails on $check_name alone" \
    env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" \
    FAKE_PREFLIGHT_OVERRIDE="${spec#*:}" SNAP_DEPLOY_EVIDENCE_BUCKET="" \
    "$SCRIPT" --sha "$FULL_SHA" --environment staging --preflight-only
  ! grep -Eq "systemd-run|compute instances (start|stop|set-scheduling)|compute scp" "$TEST_ROOT/gcloud-calls"
[ ! -s "$TEST_ROOT/cargo-calls" ] || { echo "FAIL cargo-calls not empty" >&2; FAILS=$((FAILS + 1)); }
done
echo "ok preflight-only fails on each check in isolation without side effects"

# stop_timeout accepts only positive, finite durations.
for bad_timeout in unavailable infinity 0 0s 0.0s abc 35secx -5s "1min 0s" "0s 30s"; do
  : >"$TEST_ROOT/gcloud-calls"
  check_failure "preflight: FAIL stop_timeout" \
    "stop_timeout rejects '$bad_timeout'" \
    env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" \
    FAKE_PREFLIGHT_OVERRIDE="TIMEOUT=$bad_timeout" SNAP_DEPLOY_EVIDENCE_BUCKET="" \
    "$SCRIPT" --sha "$FULL_SHA" --environment staging --preflight-only
done
for good_timeout in 35sec 35s 35 1min 0.5s 2h "1min 30s" "1h 30min" "1min 22s"; do
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" \
    FAKE_PREFLIGHT_OVERRIDE="TIMEOUT=$good_timeout" SNAP_DEPLOY_EVIDENCE_BUCKET="" \
    "$SCRIPT" --sha "$FULL_SHA" --environment staging --preflight-only \
    >"$TEST_ROOT/preflight-timeout.out" 2>&1 || { cat "$TEST_ROOT/preflight-timeout.out"; FAILS=$((FAILS + 1)); }
  grep -Fq "preflight: PASS stop_timeout (actual=$good_timeout)" "$TEST_ROOT/preflight-timeout.out"
done
PASS=$((PASS + 1))
echo "ok stop_timeout accepts only positive finite durations"
: >"$TEST_ROOT/gcloud-calls"
check_failure "read-only dry run requires an already-running" \
  "stopped VM dry-run refuses without mutating" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" FAKE_VM_STATUS=TERMINATED \
  SNAP_DEPLOY_EVIDENCE_BUCKET="" "$SCRIPT" --sha "$FULL_SHA" --environment staging --dry-run-only || true
! grep -Eq "systemd-run|compute instances (start|stop|set-scheduling)" "$TEST_ROOT/gcloud-calls"

: >"$TEST_ROOT/gcloud-calls"
check_failure "live staging requires COMPILER_VM_RESERVATION_HELPER" \
  "missing shared guard fails closed" \
  env -u COMPILER_VM_RESERVATION_HELPER HOME="$TEST_ROOT/empty-home" PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  COMPILER_VM_RESERVATION_HELPER="" "$SCRIPT" --sha "$FULL_SHA" --environment staging || true
! grep -Eq "systemd-run|compute instances (start|stop|set-scheduling)" "$TEST_ROOT/gcloud-calls"

cat >"$TEST_ROOT/fake_guard.py" <<'PYGUARD'
import os, sys
with open(os.path.join(os.environ["TEST_ROOT"], "guard-calls"), "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
with open(os.path.join(os.environ["TEST_ROOT"], "events"), "a") as f:
    f.write("guard " + " ".join(sys.argv[1:]) + "\n")
if sys.argv[1] == "acquire":
    if os.environ.get("FAKE_LOCK_CONFLICT") == "1" or os.environ.get("FAKE_GUARD_ACQUIRE") == "1":
        sys.exit(1)
    print("a" * 32, "12345")
elif sys.argv[1] == "verify":
    count_path = os.path.join(os.environ["TEST_ROOT"], "guard-verify-count")
    try:
        with open(count_path) as f:
            n = int(f.read().strip() or "0")
    except (OSError, ValueError):
        n = 0
    n += 1
    with open(count_path, "w") as f:
        f.write(str(n))
    fail_after = os.environ.get("FAKE_GUARD_VERIFY_FAIL_AFTER")
    if fail_after is not None and n > int(fail_after):
        sys.exit(1)
    fail_at = os.environ.get("FAKE_GUARD_VERIFY_FAIL_AT")
    if fail_at is not None and n == int(fail_at):
        sys.exit(1)
elif sys.argv[1] == "release":
    if os.environ.get("FAKE_GUARD_RELEASE") == "1":
        sys.exit(1)
else:
    sys.exit(1)
PYGUARD
: >"$TEST_ROOT/gcloud-calls"
check_failure "compiler VM reservation unavailable" \
  "conflicting reservation fails without VM mutation" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" FAKE_LOCK_CONFLICT=1 \
  "$SCRIPT" --sha "$FULL_SHA" --environment staging || true
! grep -Eq "systemd-run|compute instances (start|stop|set-scheduling)" "$TEST_ROOT/gcloud-calls"

: >"$TEST_ROOT/gcloud-calls"
check_failure "refusing to take over a running staging VM" \
  "running VM refused even after guard acquisition" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" \
  "$SCRIPT" --sha "$FULL_SHA" --environment staging || true
! grep -Eq "systemd-run|compute instances (start|stop|set-scheduling)" "$TEST_ROOT/gcloud-calls"
! grep -q "^release " "$TEST_ROOT/guard-calls"
: >"$TEST_ROOT/gcloud-calls"
: >"$TEST_ROOT/guard-calls"
check_failure "failed to start staging VM" \
  "uncertain start attempts owned shutdown and retains reservation" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" FAKE_VM_STATUS=TERMINATED FAKE_START_FAIL=1 \
  "$SCRIPT" --sha "$FULL_SHA" --environment staging || true
grep -Eq '^compute instances start ' "$TEST_ROOT/gcloud-calls" || { echo "FAIL grep assertion" >&2; FAILS=$((FAILS + 1)); }
grep -Eq '^compute instances stop ' "$TEST_ROOT/gcloud-calls" || { echo "FAIL grep assertion" >&2; FAILS=$((FAILS + 1)); }
grep -q '^verify ' "$TEST_ROOT/guard-calls"
! grep -q '^release ' "$TEST_ROOT/guard-calls"

: >"$TEST_ROOT/events"
printf 'DEPLOY\n' | env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" \
  SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" \
  FAKE_VM_STATUS=TERMINATED "$SCRIPT" --sha "$FULL_SHA" --environment staging \
  >"$TEST_ROOT/live.out" 2>&1 || { cat "$TEST_ROOT/live.out"; FAILS=$((FAILS + 1)); }
python3 - "$TEST_ROOT/events" <<'PYORDER'
import sys
from pathlib import Path
lines = Path(sys.argv[1]).read_text().splitlines()
idx = lambda prefix: next(i for i, line in enumerate(lines) if line.startswith(prefix))
assert idx("guard acquire") < idx("gcloud compute instances set-scheduling")
assert idx("gcloud compute instances start") < idx("gcloud compute instances stop") < idx("guard release")
PYORDER
python3 - "$TEST_ROOT/live.out" "$TEST_ROOT/canary.jsonl" <<'PYCANARY'
import json
import sys
from pathlib import Path

output = Path(sys.argv[1]).read_text().splitlines()
expected = next(line.removeprefix("canary_id: ") for line in output if line.startswith("canary_id: "))
record = json.loads(Path(sys.argv[2]).read_text().splitlines()[-1])
assert record["canary_id"] == expected, (record["canary_id"], expected)
assert record["canary_id"] != "$2"
PYCANARY
PASS=$((PASS + 1))
echo "ok successful mocked staging acquires before scheduling and stops before release"

# Checkpoint gate: an unavailable pre-deploy checkpoint must block the
# live deploy with a clear error, not pass silently.
export STUB SCRIPT FULL_SHA TEST_ROOT
check_failure "checkpoint unavailable" \
  "unavailable checkpoint blocks live deploy" \
  bash -c 'printf "DEPLOY\n" | env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" FAKE_VM_STATUS=TERMINATED FAKE_PREFLIGHT_OVERRIDE=CHECKPOINT_META=unavailable "$SCRIPT" --sha "$FULL_SHA" --environment staging' || true

# 2.5d: finish() polls describe until TERMINATED before releasing; a
# VM that never reaches TERMINATED retains the reservation.
: >"$TEST_ROOT/events"; : >"$TEST_ROOT/gcloud-calls"; : >"$TEST_ROOT/guard-calls"
rm -f "$TEST_ROOT/stopped" "$TEST_ROOT/describe-count"
printf 'DEPLOY\n' | env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" \
  SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" \
  FAKE_VM_STATUS=TERMINATED FAKE_STOP_POLL=1 STAGING_STOP_POLL_SECS=1 \
  "$SCRIPT" --sha "$FULL_SHA" --environment staging >"$TEST_ROOT/poll.out" 2>&1 \
  || { cat "$TEST_ROOT/poll.out"; FAILS=$((FAILS + 1)); }
python3 - "$TEST_ROOT/events" "$TEST_ROOT/describe-count" <<'PYPOLL'
import sys
from pathlib import Path
lines = Path(sys.argv[1]).read_text().splitlines()
idx = lambda prefix: next(i for i, line in enumerate(lines) if line.startswith(prefix))
assert idx("gcloud compute instances stop") < idx("describe-status:RUNNING"), "no post-stop poll"
assert idx("describe-status:TERMINATED") < idx("guard release"), "release before TERMINATED observed"
assert int(Path(sys.argv[2]).read_text()) >= 2, "expected at least two post-stop describe polls"
PYPOLL
PASS=$((PASS + 1))
echo "ok finish() polls TERMINATED before releasing reservation"

: >"$TEST_ROOT/events"; : >"$TEST_ROOT/gcloud-calls"; : >"$TEST_ROOT/guard-calls"
rm -f "$TEST_ROOT/stopped" "$TEST_ROOT/describe-count"
check_failure "staging shutdown unconfirmed" \
  "stop without TERMINATED retains reservation" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" FAKE_VM_STATUS=TERMINATED \
  FAKE_STOP_NEVER=1 STAGING_STOP_TIMEOUT_SECS=2 STAGING_STOP_POLL_SECS=1 \
  "$SCRIPT" --sha "$FULL_SHA" --environment staging || true
! grep -q '^release ' "$TEST_ROOT/guard-calls"

# Reservation guard failure modes (task 1.5): acquire failure mutates
# nothing; ownership lost mid-run stops before deploy.sh and retains
# the reservation; a failed release after a confirmed stop fails the
# run instead of reporting success.
: >"$TEST_ROOT/gcloud-calls"
: >"$TEST_ROOT/guard-calls"
check_failure "compiler VM reservation unavailable" \
  "acquire failure mutates nothing and releases nothing" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" FAKE_GUARD_ACQUIRE=1 \
  "$SCRIPT" --sha "$FULL_SHA" --environment staging || true
! grep -Eq "systemd-run|compute instances (start|stop|set-scheduling)" "$TEST_ROOT/gcloud-calls"
! grep -q '^release ' "$TEST_ROOT/guard-calls"

: >"$TEST_ROOT/gcloud-calls"
: >"$TEST_ROOT/guard-calls"
: >"$TEST_ROOT/ssh-calls"
rm -f "$TEST_ROOT/guard-verify-count"
check_failure "compiler VM reservation ownership lost" \
  "ownership lost mid-run stops before deploy.sh and retains reservation" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" FAKE_VM_STATUS=TERMINATED \
  FAKE_GUARD_VERIFY_FAIL_AFTER=1 "$SCRIPT" --sha "$FULL_SHA" --environment staging || true
! grep -q 'install.sh' "$TEST_ROOT/ssh-calls"
! grep -Eq '^compute instances stop ' "$TEST_ROOT/gcloud-calls"
! grep -q '^release ' "$TEST_ROOT/guard-calls"

# True mid-run loss: fail only the pre-deploy verify (#4 of 5). The VM
# was started, so finish() must re-verify (#5, succeeds here) and stop
# it, but must not deploy or release.
: >"$TEST_ROOT/gcloud-calls"
: >"$TEST_ROOT/guard-calls"
: >"$TEST_ROOT/ssh-calls"
rm -f "$TEST_ROOT/guard-verify-count"
printf 'DEPLOY\n' | check_failure "compiler VM reservation ownership lost" \
  "ownership lost at pre-deploy verify stops before deploy.sh, stops VM, retains reservation" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" FAKE_VM_STATUS=TERMINATED \
  FAKE_GUARD_VERIFY_FAIL_AT=4 "$SCRIPT" --sha "$FULL_SHA" --environment staging
! grep -q 'install.sh' "$TEST_ROOT/ssh-calls"
grep -Eq '^compute instances stop ' "$TEST_ROOT/gcloud-calls" || { echo "FAIL grep assertion" >&2; FAILS=$((FAILS + 1)); }
! grep -q '^release ' "$TEST_ROOT/guard-calls"
[ "$(cat "$TEST_ROOT/guard-verify-count")" = 5 ]

: >"$TEST_ROOT/events"
printf 'DEPLOY\n' | env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" \
  SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" \
  FAKE_VM_STATUS=TERMINATED FAKE_GUARD_RELEASE=1 "$SCRIPT" --sha "$FULL_SHA" --environment staging \
  >"$TEST_ROOT/release-fail.out" 2>&1 && { cat "$TEST_ROOT/release-fail.out"; exit 1; }
grep -Fq "reservation release unconfirmed" "$TEST_ROOT/release-fail.out" || { echo "FAIL grep assertion at line 514" >&2; FAILS=$((FAILS + 1)); }
python3 - "$TEST_ROOT/events" <<'PYORDER'
import sys
from pathlib import Path
lines = Path(sys.argv[1]).read_text().splitlines()
idx = lambda prefix: next(i for i, line in enumerate(lines) if line.startswith(prefix))
assert idx("gcloud compute instances stop") < idx("guard release")
PYORDER
PASS=$((PASS + 1))
echo "ok reservation guard: acquire failure, mid-run ownership loss, release failure"




grep -Fq "deploy-cloud-shell-staging-main:" "$REPO_DIR/Makefile" || { echo "FAIL grep assertion at line 528" >&2; FAILS=$((FAILS + 1)); }
grep -Fq 'git rev-parse origin/main' "$REPO_DIR/Makefile" || { echo "FAIL grep assertion at line 529" >&2; FAILS=$((FAILS + 1)); }
grep -Fq -- '--environment staging' "$REPO_DIR/Makefile" || { echo "FAIL grep assertion at line 530" >&2; FAILS=$((FAILS + 1)); }
PASS=$((PASS + 1))
echo "ok staging-main convenience target uses origin/main"

grep -Fq "deploy-cloud-shell-production-main:" "$REPO_DIR/Makefile" || { echo "FAIL grep assertion at line 534" >&2; FAILS=$((FAILS + 1)); }
grep -Fq -- '--environment production --confirm-production' "$REPO_DIR/Makefile" || { echo "FAIL grep assertion at line 535" >&2; FAILS=$((FAILS + 1)); }
PASS=$((PASS + 1))
echo "ok production-main convenience target preserves confirmation"

for _t in "deploy-staging:" "deploy-production:" "deploy-staging-dry-run:" "deploy-staging-preflight:" "drill:" "release-lease:" "help:"; do
  grep -Fq "$_t" "$REPO_DIR/Makefile" || { echo "missing one-line target: $_t" >&2; exit 1; }
done
grep -Fq 'git fetch origin main' "$REPO_DIR/Makefile" || { echo "FAIL grep assertion at line 542" >&2; FAILS=$((FAILS + 1)); }
grep -Fq -- '--dry-run-only' "$REPO_DIR/Makefile" || { echo "FAIL grep assertion at line 543" >&2; FAILS=$((FAILS + 1)); }
grep -Fq -- '--preflight-only' "$REPO_DIR/Makefile" || { echo "FAIL grep assertion at line 544" >&2; FAILS=$((FAILS + 1)); }
PASS=$((PASS + 1))
echo "ok one-line make aliases (deploy-staging/drill/release-lease/help) fetch origin/main"

grep -Fq -- '--clear-termination-time' "$SCRIPT" || { echo "FAIL grep assertion at line 548" >&2; FAILS=$((FAILS + 1)); }
grep -Fq -- '--clear-max-run-duration' "$SCRIPT" || { echo "FAIL grep assertion at line 549" >&2; FAILS=$((FAILS + 1)); }
PASS=$((PASS + 1))
echo "ok stopped staging VM clears stale termination schedules"

grep -Fq 'SNAP_DEPLOY_EVIDENCE_BUCKET ?= titan-project-10122026-snap-deploy-evidence' "$REPO_DIR/Makefile" || { echo "FAIL grep assertion at line 553" >&2; FAILS=$((FAILS + 1)); }
PASS=$((PASS + 1))
echo "ok evidence bucket default is configured"

grep -Fq '/etc/tmpfiles.d/snap-deploy.conf' "$REPO_DIR/deploy/provision.sh" || { echo "FAIL grep assertion at line 557" >&2; FAILS=$((FAILS + 1)); }
grep -Fq 'systemd-tmpfiles --create' "$REPO_DIR/deploy/provision.sh" || { echo "FAIL grep assertion at line 558" >&2; FAILS=$((FAILS + 1)); }
PASS=$((PASS + 1))
echo "ok provisioner recreates the install lock dir on every boot via tmpfiles"

grep -Fq -- '--preflight-only' "$REPO_DIR/Makefile" || { echo "FAIL grep assertion at line 562" >&2; FAILS=$((FAILS + 1)); }
PASS=$((PASS + 1))
echo "ok Makefile forwards PREFLIGHT_ONLY to the wrapper"

grep -Fq 'GCP_PROJECT ?= portfolio-manager-485109' "$REPO_DIR/Makefile" || { echo "FAIL grep assertion at line 566" >&2; FAILS=$((FAILS + 1)); }
grep -Fq 'GCP_ZONE ?= us-central1-a' "$REPO_DIR/Makefile" || { echo "FAIL grep assertion at line 567" >&2; FAILS=$((FAILS + 1)); }
grep -Fq 'STAGING_INSTANCE ?= titan-compiler-vm' "$REPO_DIR/Makefile" || { echo "FAIL grep assertion at line 568" >&2; FAILS=$((FAILS + 1)); }
grep -Fq 'PRODUCTION_INSTANCE ?= portfolio-manager-rust' "$REPO_DIR/Makefile" || { echo "FAIL grep assertion at line 569" >&2; FAILS=$((FAILS + 1)); }
PASS=$((PASS + 1))
echo "ok GCP deployment defaults are configured"

echo "cloud-shell-deploy tests: $PASS passed, $FAILS failed"
[ "$FAILS" -eq 0 ]
