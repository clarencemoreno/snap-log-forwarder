#!/usr/bin/env bash
# integration.sh — OPT-IN real-Linux integration suite for the deploy path.
#
# The stubbed harness (tests/run_tests.sh) proves control flow; this suite
# proves the real thing: real flock(2), real sudo, real rename(2), real
# systemd. It touches systemd, sudo, and process kills, so it must only run
# on the DEDICATED test VM — which is persistent and re-used across runs
# (the cleanup trap resets the suite's own state after every run).
#
# VM requirements (review round 5):
#   - Debian 13, ~2 vCPUs, ~512 MiB RAM — a minimal prebuilt image is fine;
#     nothing here compiles Rust.
#   - Unprivileged deploy user with passwordless sudo ON THIS VM ONLY.
#   - Separate from staging and production; never re-pointed at them. Keep
#     a clean base image/snapshot in case a rebuild is ever wanted.
#   - Copy the repo to the VM and run, as the deploy user:
#       RUN_INTEGRATION=1 make test-deploy-integration
#
# Cadence: optional and separately invoked. Never a dependency of
# `make test`/`make check` or routine per-change CI. Run manually when
# deploy code changes and before a deployment trial/release.
#
# What the suite creates and removes (cleanup trap):
#   - two throwaway systemd units (snap-itest, snap-itest-b)
#   - root-owned install dirs /opt/snap-itest and /opt/snap-itest-b
#   - the fixed install lock dir /run/lock/snap-deploy (the installer's
#     canonical lock location — the suite uses the REAL path; install.sh
#     refuses env overrides by design)
set -uo pipefail

if [ "${RUN_INTEGRATION:-0}" != 1 ]; then
  echo "integration: opt-in suite — set RUN_INTEGRATION=1 on the dedicated test VM to run"
  exit 0
fi

PASS=0; FAIL=0; SKIP=0
check() { # check <name> <expected> <actual>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "  ok   $1"
  else FAIL=$((FAIL+1)); echo "  FAIL $1 (expected [$2] got [$3])"; fi
}
skip() { SKIP=$((SKIP+1)); echo "  skip $1 ($2)"; }
die() { echo "integration: $*" >&2; exit 2; }

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
INSTALLER="$REPO_ROOT/deploy/install.sh"
BIN=snap-log-forwarder
DIR_A=/opt/snap-itest
DIR_B=/opt/snap-itest-b
SVC_A=snap-itest
SVC_B=snap-itest-b
LOCK_ROOT=/run/lock/snap-deploy
WORK="${TMPDIR:-/tmp}/snap-itest-work.$$"

for c in flock sha256sum realpath setsid sudo systemctl python3; do
  command -v "$c" >/dev/null 2>&1 || die "required tool missing: $c"
done
[ -x "$INSTALLER" ] || die "installer not found: $INSTALLER"
sudo -n true 2>/dev/null || die "passwordless sudo required on the dedicated test VM"

KEEP=0
cleanup() {
  sudo -n systemctl stop "$SVC_A" "$SVC_B" 2>/dev/null || true
  sudo -n rm -f "/etc/systemd/system/$SVC_A.service" "/etc/systemd/system/$SVC_B.service" 2>/dev/null || true
  sudo -n systemctl daemon-reload 2>/dev/null || true
  sudo -n rm -rf "$DIR_A" "$DIR_B" "$LOCK_ROOT" 2>/dev/null || true
  if [ "$KEEP" = 1 ]; then
    echo "integration: failure — logs retained in $WORK for diagnosis"
  else
    rm -rf "$WORK" 2>/dev/null || true
  fi
}
trap cleanup EXIT

setup_unit() { # setup_unit <dir> <service>
  sudo -n install -d -o root -g root -m 0755 "$1"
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

root_stub() { # root_stub <dir> <marker>: seed a root-owned dir as the deploy user
  local tmp; tmp="$(mktemp)"
  printf '#!/bin/sh\n# %s\nexec sleep 3600\n' "$2" > "$tmp"
  sudo -n install -o root -g root -m 0755 "$tmp" "$1/$BIN"
  rm -f "$tmp"
}

stub_binary() { # stub_binary <dir> <marker>: user-owned staging dir
  printf '#!/bin/sh\n# %s\nexec sleep 3600\n' "$2" > "$1/$BIN"
}

digest() { sha256sum "$1" | awk '{print $1}'; }
main_pid() { systemctl show -p MainPID --value "$SVC_A"; }
lock_file() { printf '%s/snap-deploy-%s.lock' "$LOCK_ROOT" "$(printf '%s' "$(realpath "$1")/$BIN" | sha256sum | cut -c1-32)"; }
my_pgid() { ps -o pgid= -p $$ | tr -d ' '; }

stage_run() { # stage_run <staging-dir> <version>: user-owned staging with .new + checksum
  mkdir -p "$1"
  stub_binary "$1" "$2"
  cp "$1/$BIN" "$1/$BIN.new"
  ( cd "$1" && sha256sum "$BIN.new" > "$BIN.new.sha256" )
}

run_install() { # run_install <staging> <version> <install-dir> <service> [env overrides...]
  # Fixed settings first, caller overrides LAST (later env assignments win),
  # so P2 can pass REMOTE_SUDO= and actually deny sudo.
  local staging="$1" ver="$2" idir="$3" svc="$4"; shift 4
  stage_run "$staging" "$ver"
  env INSTALL_DIR="$idir" BINARY_NAME="$BIN" SERVICE_NAME="$svc" \
      DRAIN_TIMEOUT_SECS=10 HEALTH_CHECK_SECS=10 REMOTE_SUDO='sudo -n' \
      STAGING_DIR="$staging" HEALTH_CHECK_CMD="systemctl is-active --quiet $svc" \
      "$@" bash "$INSTALLER" "itest-$ver"
}

start_install_detached() { # start_install_detached <staging> <version> <hook-dir> -> echoes pid
  local staging="$1" ver="$2" hook="$3"
  stage_run "$staging" "$ver"
  setsid env SNAP_TEST_HOOK_DIR="$hook" INSTALL_DIR="$DIR_A" BINARY_NAME="$BIN" \
    SERVICE_NAME="$SVC_A" DRAIN_TIMEOUT_SECS=10 HEALTH_CHECK_SECS=10 \
    REMOTE_SUDO='sudo -n' STAGING_DIR="$staging" \
    HEALTH_CHECK_CMD="systemctl is-active --quiet $SVC_A" \
    bash "$INSTALLER" "itest-$ver" > "$WORK/$ver.log" 2>&1 &
  echo $!
}

kill_pg_safe() { # kill_pg_safe <pid>: SIGKILL the process group, but NEVER our own
  local pgid; pgid="$(ps -o pgid= -p "$1" | tr -d ' ')"
  [ -z "$pgid" ] && return 0
  if [ "$pgid" = "$(my_pgid)" ]; then die "refusing to kill the invoking process group"; fi
  kill -9 -"$pgid" 2>/dev/null || true
}

wait_hook() { # wait_hook <hook-file> -> yes/no
  for _ in $(seq 1 200); do [ -e "$1" ] && { echo yes; return; }; sleep 0.1; done
  echo no
}

echo "== setup =="
mkdir -p "$WORK"
setup_unit "$DIR_A" "$SVC_A"
setup_unit "$DIR_B" "$SVC_B"
sudo -n install -d -o root -g root -m 0755 "$LOCK_ROOT"
root_stub "$DIR_A" VERSION-1
root_stub "$DIR_B" VERSION-1
sudo -n systemctl start "$SVC_A" "$SVC_B"
sleep 1
check "unit A active" active "$(systemctl show -p ActiveState --value "$SVC_A")"
check "unit B active" active "$(systemctl show -p ActiveState --value "$SVC_B")"
D1="$(digest "$DIR_A/$BIN")"

echo "== P1: authorized install (unprivileged user, root-owned dir, sudo -n) =="
OUT="$(run_install "$WORK/p1" VERSION-2 "$DIR_A" "$SVC_A" 2>&1)"; RC=$?
check "install exit code" 0 $RC
check "result marker rollback=none" 1 "$(printf '%s\n' "$OUT" | grep -c '^INSTALL_RESULT rollback=none$')"
check "live binary is the new build" "$(digest "$WORK/p1/$BIN.new")" "$(digest "$DIR_A/$BIN")"
check ".prev keeps the old build" "$D1" "$(digest "$DIR_A/$BIN.prev")"
check "service active after install" active "$(systemctl show -p ActiveState --value "$SVC_A")"
D_AFTER_P1="$(digest "$DIR_A/$BIN")"   # P2 must compare against THIS digest

echo "== P2: denied privileged preparation leaves PID and digest untouched =="
PID_BEFORE="$(main_pid)"
OUT="$(run_install "$WORK/p2" VERSION-3 "$DIR_A" "$SVC_A" REMOTE_SUDO= 2>&1)"; RC=$?
check "install refused" 1 $RC
check "marker rollback=none" 1 "$(printf '%s\n' "$OUT" | grep -c '^INSTALL_RESULT rollback=none$')"
check "MainPID unchanged" "$PID_BEFORE" "$(main_pid)"
check "live digest unchanged (post-P1)" "$D_AFTER_P1" "$(digest "$DIR_A/$BIN")"
sudo -n systemctl start "$SVC_A" 2>/dev/null || true

echo "== L1: same target, different staging roots, contend on one lock =="
LOCKF="$(lock_file "$DIR_A")"
sudo -n touch "$LOCKF" && sudo -n chmod 0666 "$LOCKF"
# Holder must be a killable UNIT: `flock FILE sleep N` forks the command and
# hands it the locked fd, so killing only flock leaves the lock held until
# the child exits. setsid + kill_pg_safe tears down flock AND its child.
setsid flock "$LOCKF" sleep 20 & HOLDER=$!
sleep 0.5
OUT_A="$(run_install "$WORK/l1a" VERSION-4 "$DIR_A" "$SVC_A" 2>&1)"; RC_A=$?
run_install "$WORK/l1b" VERSION-4 "$DIR_A" "$SVC_A" >/dev/null 2>&1; RC_B=$?
check "first concurrent install refused" 1 $RC_A
check "refusal is a confirmed no-op" 1 "$(printf '%s\n' "$OUT_A" | grep -c '^INSTALL_RESULT rollback=none$')"
check "second concurrent install refused" 1 $RC_B
check "live binary untouched" "$D_AFTER_P1" "$(digest "$DIR_A/$BIN")"
kill_pg_safe "$HOLDER"
wait "$HOLDER" 2>/dev/null || true

echo "== L2: independent targets proceed concurrently =="
run_install "$WORK/l2a" VERSION-5 "$DIR_B" "$SVC_B" > "$WORK/l2a.log" 2>&1 & PA=$!
run_install "$WORK/l2b" VERSION-5 "$DIR_A" "$SVC_A" > "$WORK/l2b.log" 2>&1 & PB=$!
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
kill_pg_safe "$HOLDER"
wait "$HOLDER" 2>/dev/null || true
sleep 0.3
OUT="$(run_install "$WORK/l3" VERSION-6 "$DIR_A" "$SVC_A" 2>&1)"; RC=$?
check "next deploy acquires the freed lock" 0 $RC
check "result marker rollback=none" 1 "$(printf '%s\n' "$OUT" | grep -c '^INSTALL_RESULT rollback=none$')"

echo "== S1: SIGKILL just BEFORE the atomic replace (after the backup) =="
HOOK="$WORK/hook1"; mkdir -p "$HOOK"
D_PRE="$(digest "$DIR_A/$BIN")"
INST="$(start_install_detached "$WORK/s1" VERSION-7 "$HOOK")"
check "reached the pre-swap hook" yes "$(wait_hook "$HOOK/before_swap")"
kill_pg_safe "$INST"; wait "$INST" 2>/dev/null || true
check "live stays executable" yes "$( [ -x "$DIR_A/$BIN" ] && echo yes || echo no )"
check "live still the old build" "$D_PRE" "$(digest "$DIR_A/$BIN")"
check ".prev holds the old build" "$D_PRE" "$(digest "$DIR_A/$BIN.prev")"
sudo -n systemctl start "$SVC_A" 2>/dev/null || true

echo "== S2: SIGKILL just AFTER the atomic replace =="
HOOK="$WORK/hook2"; mkdir -p "$HOOK"
D_OLD="$(digest "$DIR_A/$BIN")"
INST="$(start_install_detached "$WORK/s2" VERSION-8 "$HOOK")"
# The installer pauses at before_swap first; release it, then kill at
# after_swap — the exact post-rename moment.
check "reached the pre-swap hook" yes "$(wait_hook "$HOOK/before_swap")"
touch "$HOOK/release_before_swap"
check "reached the post-swap hook" yes "$(wait_hook "$HOOK/after_swap")"
kill_pg_safe "$INST"; wait "$INST" 2>/dev/null || true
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
# NOTE: invoke the installer directly — run_install would re-stage and undo
# the corruption.
OUT="$(env INSTALL_DIR="$DIR_A" BINARY_NAME="$BIN" SERVICE_NAME="$SVC_A" \
  DRAIN_TIMEOUT_SECS=10 HEALTH_CHECK_SECS=10 REMOTE_SUDO='sudo -n' \
  STAGING_DIR="$WORK/st1" HEALTH_CHECK_CMD="systemctl is-active --quiet $SVC_A" \
  bash "$INSTALLER" itest-st1 2>&1)"; RC=$?
check "checksum mismatch aborts" 1 $RC
check "marker rollback=none" 1 "$(printf '%s\n' "$OUT" | grep -c '^INSTALL_RESULT rollback=none$')"
check "MainPID unchanged" "$PID_BEFORE" "$(main_pid)"
check "live digest unchanged" "$D_LIVE" "$(digest "$DIR_A/$BIN")"

skip "staging-root ownership/symlink/mode rejection" "deploy.sh-side; harness T18/T21 + runbook driver procedure"
skip "SSH disconnect -> rollback=unknown + staging retention" "deploy.sh-side; harness T24/T25 + runbook failure playbook"

echo
echo "RESULT: $PASS passed, $FAIL failed, $SKIP skipped (documented deploy.sh-side coverage)"
[ "$FAIL" = 0 ] || KEEP=1
[ "$FAIL" = 0 ]
