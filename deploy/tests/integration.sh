#!/usr/bin/env bash
# integration.sh — OPT-IN real-Linux integration suite for the deploy path.
#
# The stubbed harness (tests/run_tests.sh) proves control flow; this suite
# proves the real thing: real flock(2), real sudo, real rename(2), real
# systemd. It is DESTRUCTIVE by design and must only run on a DISPOSABLE VM.
#
# Provisioning (docs/deploy-runbook.md §Integration suite):
#   - disposable Debian 13 VM (e2-micro is fine; nothing here is perf-bound)
#   - unprivileged deploy user with passwordless sudo ON THIS VM ONLY
#   - repo (or deploy/ tree) copied to the VM; run as the deploy user:
#       RUN_INTEGRATION=1 bash deploy/tests/integration.sh
#
# What the suite creates and removes (cleanup trap):
#   - two throwaway systemd units (snap-itest, snap-itest-b)
#   - root-owned install dirs /opt/snap-itest and /opt/snap-itest-b
#   - a suite-local lock dir under /tmp (test seam: SNAP_DEPLOY_LOCK_DIR)
#
# Coverage (review round 4, comment 1/2):
#   P  permissions: authorized install succeeds; denied privileged
#      preparation leaves the old MainPID and binary digest untouched.
#   L  locking: same target with different staging roots contends;
#      independent targets proceed concurrently; killing the ENTIRE lock-
#      holder process group lets the next deploy acquire the lock.
#   S  swap: SIGKILL the installer just before and just after the atomic
#      replace (via the SNAP_TEST_HOOK_DIR seam) — live stays executable
#      with the old or new digest; .prev keeps the old digest.
#   ST staging/transport at the installer boundary: partial copy / checksum
#      failure aborts with the service untouched and no marker-lying.
#      NOTE: staging-root ownership/symlink/mode rejections and the
#      SSH-disconnect -> rollback=unknown + staging-retention behavior are
#      enforced by deploy.sh (orchestrator side); they are covered by
#      harness T18/T21/T24 and the documented driver-run procedure in the
#      runbook — they cannot be exercised from inside the VM.
set -uo pipefail

if [ "${RUN_INTEGRATION:-0}" != 1 ]; then
  echo "integration: opt-in suite — set RUN_INTEGRATION=1 on a disposable VM to run"
  exit 0
fi

PASS=0; FAIL=0; SKIP=0
check() { # check <name> <expected> <actual>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "  ok   $1"
  else FAIL=$((FAIL+1)); echo "  FAIL $1 (expected [$2] got [$3])"; fi
}
skip() { SKIP=$((SKIP+1)); echo "  skip $1 ($2)"; }

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
INSTALLER="$REPO_ROOT/deploy/install.sh"
BIN=snap-log-forwarder
DIR_A=/opt/snap-itest
DIR_B=/opt/snap-itest-b
SVC_A=snap-itest
SVC_B=snap-itest-b
LOCK_DIR="${TMPDIR:-/tmp}/snap-itest-lock.$$"
WORK="${TMPDIR:-/tmp}/snap-itest-work.$$"

for c in flock sha256sum realpath setsid sudo systemctl; do
  command -v "$c" >/dev/null 2>&1 || { echo "integration: required tool missing: $c"; exit 2; }
done
[ -x "$INSTALLER" ] || { echo "integration: installer not found: $INSTALLER"; exit 2; }
sudo -n true 2>/dev/null || { echo "integration: passwordless sudo required on this (disposable) VM"; exit 2; }

cleanup() {
  sudo -n systemctl stop "$SVC_A" "$SVC_B" 2>/dev/null || true
  sudo -n rm -f "/etc/systemd/system/$SVC_A.service" "/etc/systemd/system/$SVC_B.service" 2>/dev/null || true
  sudo -n systemctl daemon-reload 2>/dev/null || true
  sudo -n rm -rf "$DIR_A" "$DIR_B" 2>/dev/null || true
  rm -rf "$LOCK_DIR" "$WORK" 2>/dev/null || true
}
trap cleanup EXIT

setup_unit() { # setup_unit <dir> <service>
  sudo -n mkdir -p "$1"
  sudo -n chown root:root "$1"
  sudo -n chmod 755 "$1"
  cat <<EOF | sudo -n tee "/etc/systemd/system/$2.service" >/dev/null
[Unit]
Description=snap-log-forwarder integration test (disposable)

[Service]
ExecStart=$1/$BIN
KillSignal=SIGINT
TimeoutStopSec=10

[Install]
WantedBy=multi-user.target
EOF
  sudo -n systemctl daemon-reload
}

stub_binary() { # stub_binary <dir> <version-marker>
  printf '#!/bin/sh\n# %s\nexec sleep 3600\n' "$2" > "$1/$BIN"
  sudo -n chmod 0755 "$1/$BIN"
}

digest() { sha256sum "$1" | awk '{print $1}'; }
main_pid() { systemctl show -p MainPID --value "$SVC_A"; }
lock_file() { printf '%s/snap-deploy-%s.lock' "$LOCK_DIR" "$(printf '%s' "$(realpath "$1")/$BIN" | sha256sum | cut -c1-32)"; }

run_install() { # run_install <staging-dir> <version> [extra env assignments...]
  local staging="$1" ver="$2"; shift 2
  mkdir -p "$staging"
  stub_binary "$staging" "$ver"
  cp "$staging/$BIN" "$staging/$BIN.new"
  ( cd "$staging" && sha256sum "$BIN.new" > "$BIN.new.sha256" )
  env "$@" INSTALL_DIR="${STAGING_INSTALL_DIR:-$DIR_A}" BINARY_NAME="$BIN" \
      SERVICE_NAME="${STAGING_SERVICE:-$SVC_A}" \
      DRAIN_TIMEOUT_SECS=10 HEALTH_CHECK_SECS=10 \
      REMOTE_SUDO='sudo -n' STAGING_DIR="$staging" SNAP_DEPLOY_LOCK_DIR="$LOCK_DIR" \
      HEALTH_CHECK_CMD="systemctl is-active --quiet ${STAGING_SERVICE:-$SVC_A}" \
      bash "$INSTALLER" "itest-$ver"
}

kill_pg() { # kill_pg <pid>: SIGKILL the whole process group (as a killed deploy would)
  local pgid
  pgid="$(ps -o pgid= -p "$1" | tr -d ' ')"
  [ -n "$pgid" ] && kill -9 -"$pgid" 2>/dev/null || true
}

echo "== setup =="
mkdir -p "$LOCK_DIR" "$WORK"
setup_unit "$DIR_A" "$SVC_A"
setup_unit "$DIR_B" "$SVC_B"
stub_binary "$DIR_A" VERSION-1
stub_binary "$DIR_B" VERSION-1
sudo -n systemctl start "$SVC_A" "$SVC_B"
sleep 1
check "unit A active" active "$(systemctl show -p ActiveState --value "$SVC_A")"
check "unit B active" active "$(systemctl show -p ActiveState --value "$SVC_B")"
D1="$(digest "$DIR_A/$BIN")"

echo "== P1: authorized install (unprivileged user, root-owned dir, sudo -n) =="
OUT="$(run_install "$WORK/p1" VERSION-2 2>&1)"; RC=$?
check "install exit code" 0 $RC
check "result marker rollback=none" 1 "$(printf '%s\n' "$OUT" | grep -c '^INSTALL_RESULT rollback=none$')"
check "live binary is the new build" "$(digest "$WORK/p1/$BIN.new")" "$(digest "$DIR_A/$BIN")"
check ".prev keeps the old build" "$D1" "$(digest "$DIR_A/$BIN.prev")"
check "service active after install" active "$(systemctl show -p ActiveState --value "$SVC_A")"

echo "== P2: denied privileged preparation leaves PID and digest untouched =="
PID_BEFORE="$(main_pid)"
OUT="$(run_install "$WORK/p2" VERSION-3 REMOTE_SUDO= 2>&1)"; RC=$?
check "install refused" 1 $RC
check "marker rollback=none" 1 "$(printf '%s\n' "$OUT" | grep -c '^INSTALL_RESULT rollback=none$')"
check "MainPID unchanged" "$PID_BEFORE" "$(main_pid)"
check "live digest unchanged" "$D1" "$(digest "$DIR_A/$BIN")"
sudo -n systemctl start "$SVC_A" 2>/dev/null || true

echo "== L1: same target, different staging roots, contend on one lock =="
LOCKF="$(lock_file "$DIR_A")"
flock "$LOCKF" sleep 20 & HOLDER=$!
sleep 0.5
OUT_A="$(run_install "$WORK/l1a" VERSION-4 2>&1)"; RC_A=$?
run_install "$WORK/l1b" VERSION-4 >/dev/null 2>&1; RC_B=$?
check "first concurrent install refused" 1 $RC_A
check "refusal is a confirmed no-op" 1 "$(printf '%s\n' "$OUT_A" | grep -c '^INSTALL_RESULT rollback=none$')"
check "second concurrent install refused" 1 $RC_B
check "live binary untouched" "$D1" "$(digest "$DIR_A/$BIN")"
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null || true

echo "== L2: independent targets proceed concurrently =="
run_install "$WORK/l2a" VERSION-5 STAGING_INSTALL_DIR="$DIR_B" STAGING_SERVICE="$SVC_B" > "$WORK/l2a.log" 2>&1 & PA=$!
run_install "$WORK/l2b" VERSION-5 > "$WORK/l2b.log" 2>&1 & PB=$!
wait "$PA"; RC_A=$?
wait "$PB"; RC_B=$?
check "target B install succeeded" 0 $RC_A
check "target A install succeeded" 0 $RC_B
check "B live is new" "$(digest "$WORK/l2a/$BIN.new")" "$(digest "$DIR_B/$BIN")"
check "A live is new" "$(digest "$WORK/l2b/$BIN.new")" "$(digest "$DIR_A/$BIN")"

echo "== L3: killing the lock-holder process group frees the lock =="
LOCKF="$(lock_file "$DIR_A")"
setsid bash -c "exec flock '$LOCKF' sleep 60" & HOLDER=$!
sleep 0.5
kill_pg "$HOLDER"
wait "$HOLDER" 2>/dev/null || true
sleep 0.3
OUT="$(run_install "$WORK/l3" VERSION-6 2>&1)"; RC=$?
check "next deploy acquires the freed lock" 0 $RC
check "result marker rollback=none" 1 "$(printf '%s\n' "$OUT" | grep -c '^INSTALL_RESULT rollback=none$')"

echo "== S1: SIGKILL just BEFORE the atomic replace =="
HOOK="$WORK/hook1"; mkdir -p "$HOOK"
D_PRE="$(digest "$DIR_A/$BIN")"
SNAP_TEST_HOOK_DIR="$HOOK" run_install "$WORK/s1" VERSION-7 > "$WORK/s1.log" 2>&1 & INST=$!
for _ in $(seq 1 200); do [ -e "$HOOK/before_swap" ] && break; sleep 0.1; done
check "reached the pre-swap hook" yes "$( [ -e "$HOOK/before_swap" ] && echo yes || echo no )"
kill_pg "$INST"; wait "$INST" 2>/dev/null || true
check "live stays executable" yes "$( [ -x "$DIR_A/$BIN" ] && echo yes || echo no )"
check "live still the old build" "$D_PRE" "$(digest "$DIR_A/$BIN")"
sudo -n systemctl start "$SVC_A" 2>/dev/null || true

echo "== S2: SIGKILL just AFTER the atomic replace =="
HOOK="$WORK/hook2"; mkdir -p "$HOOK"
D_OLD="$(digest "$DIR_A/$BIN")"
SNAP_TEST_HOOK_DIR="$HOOK" run_install "$WORK/s2" VERSION-8 > "$WORK/s2.log" 2>&1 & INST=$!
for _ in $(seq 1 200); do [ -e "$HOOK/after_swap" ] && break; sleep 0.1; done
check "reached the post-swap hook" yes "$( [ -e "$HOOK/after_swap" ] && echo yes || echo no )"
kill_pg "$INST"; wait "$INST" 2>/dev/null || true
check "live stays executable" yes "$( [ -x "$DIR_A/$BIN" ] && echo yes || echo no )"
check "live is the new build" "$(digest "$WORK/s2/$BIN.new")" "$(digest "$DIR_A/$BIN")"
check ".prev still holds the previous build" "$D_OLD" "$(digest "$DIR_A/$BIN.prev")"
sudo -n systemctl start "$SVC_A" 2>/dev/null || true

echo "== ST1: partial/corrupted staged binary aborts with the service untouched =="
PID_BEFORE="$(main_pid)"
D_LIVE="$(digest "$DIR_A/$BIN")"
mkdir -p "$WORK/st1"
stub_binary "$WORK/st1" SRC
cp "$WORK/st1/$BIN" "$WORK/st1/$BIN.new"
( cd "$WORK/st1" && sha256sum "$BIN.new" > "$BIN.new.sha256" )
printf 'TRUNCATED-GARBAGE' >> "$WORK/st1/$BIN.new"   # partial copy AFTER the checksum was written
OUT="$(env INSTALL_DIR="$DIR_A" BINARY_NAME="$BIN" SERVICE_NAME="$SVC_A" \
  DRAIN_TIMEOUT_SECS=10 HEALTH_CHECK_SECS=10 REMOTE_SUDO='sudo -n' \
  STAGING_DIR="$WORK/st1" SNAP_DEPLOY_LOCK_DIR="$LOCK_DIR" \
  HEALTH_CHECK_CMD="systemctl is-active --quiet $SVC_A" \
  bash "$INSTALLER" itest-st1 2>&1)"; RC=$?
check "checksum mismatch aborts" 1 $RC
check "marker rollback=none" 1 "$(printf '%s\n' "$OUT" | grep -c '^INSTALL_RESULT rollback=none$')"
check "MainPID unchanged" "$PID_BEFORE" "$(main_pid)"
check "live digest unchanged" "$D_LIVE" "$(digest "$DIR_A/$BIN")"

skip "staging-root ownership/symlink/mode rejection" "deploy.sh-side; harness T18/T21 + runbook driver procedure"
skip "SSH disconnect -> rollback=unknown + staging retention" "deploy.sh-side; harness T24 + runbook failure playbook"

echo
echo "RESULT: $PASS passed, $FAIL failed, $SKIP skipped (documented deploy.sh-side coverage)"
[ "$FAIL" = 0 ]
