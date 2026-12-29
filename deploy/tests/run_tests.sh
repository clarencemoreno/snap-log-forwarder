#!/usr/bin/env bash
# run_tests.sh — local tests for deploy.sh / install.sh using stubbed
# ssh/scp/systemctl/cargo and a fake filesystem as the "runtime VM".
# Runs on macOS or Linux; no VM access required.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(dirname "$HERE")"
PASS=0; FAIL=0

check() { # check <name> <expected> <actual>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "  ok   $1";
  else FAIL=$((FAIL+1)); echo "  FAIL $1 (expected [$2] got [$3])"; fi
}

setup() { # fresh fake root + stub bin dir + git repo with origin
  FAKE_ROOT="$(mktemp -d)"; export FAKE_ROOT
  STUB="$FAKE_ROOT/stub"; mkdir -p "$STUB"
  # Dummy pre-authorized SSH key for the gcp_iap transport (deploy.sh
  # refuses to let gcloud publish a key).
  printf 'dummy-test-key\n' > "$FAKE_ROOT/id_ed25519"

  cat > "$STUB/cargo" <<'EOF'
#!/bin/sh
printf '%s\n' "cargo $*" >> "${FAKE_ROOT:?}/cargo_calls" 2>/dev/null || true
case "$1" in
  test) exit 0 ;;
  build) mkdir -p target/release; printf '%s' "${STUB_BIN_CONTENT:-NEWBIN}" > target/release/snap-log-forwarder ;;
esac
EOF
  cat > "$STUB/ssh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_ROOT/ssh_calls"
# remote_run sends `bash -s -- <printf-%q args>` with the script on stdin.
while [ $# -gt 0 ]; do
  case "$1" in
    -s) shift; [ "$1" = "--" ] && shift; exec bash -s -- "$@" ;;
    -i|-o|-p|-P) shift 2 ;;
    -*) shift ;;
    *) cmd="$1"; shift ;;
  esac
done
exec bash -c "$cmd"
EOF
  cat > "$STUB/scp" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_ROOT/scp_calls"
SRC=""; DST=""
while [ $# -gt 0 ]; do
  case "$1" in
    -i|-o|-P) shift 2 ;;
    -*) shift ;;
    *) if [ -z "$SRC" ]; then SRC="$1"; else DST="$1"; fi; shift ;;
  esac
done
case "$DST" in *:*) REMOTE="${DST#*:}" ;; *) REMOTE="$DST" ;; esac
# TOCTOU proof: STUB_TAMPER_ORIGINAL=1 overwrites the ORIGINAL prebuilt
# artifact after deploy.sh snapshotted it but before/at transfer time. A
# deploy that reopens the original path uploads tampered bytes; one that
# uploads its verified snapshot is unaffected.
if [ "${STUB_TAMPER_ORIGINAL:-}" = 1 ] && [ "${REMOTE##*/}" = snap-log-forwarder.new ] && [ -n "${PREBUILT_BIN:-}" ]; then
  printf 'TAMPERED-AFTER-SNAPSHOT' > "$PREBUILT_BIN"
fi
mkdir -p "$(dirname "$REMOTE")"
cp "$SRC" "$REMOTE"
# Fault injection: STUB_CRASH_INSTALL=1 turns the copied install.sh into one
# that dies before printing any result marker — a simulated hard crash /
# disconnect with an unclear install outcome.
if [ "${STUB_CRASH_INSTALL:-}" = 1 ] && [ "${REMOTE##*/}" = install.sh ]; then
  { echo 'echo "install: simulated hard crash (test)" >&2'; echo 'exit 9'; cat "$REMOTE"; } > "$REMOTE.crash" && mv "$REMOTE.crash" "$REMOTE"
fi
# Fault injection: STUB_SILENT_INSTALL=1 turns the copied install.sh into one
# that exits 0 WITHOUT printing any result marker — the success-marker gap.
if [ "${STUB_SILENT_INSTALL:-}" = 1 ] && [ "${REMOTE##*/}" = install.sh ]; then
  echo 'exit 0' > "$REMOTE"
fi
# Test-side lock-dir injection: the production install.sh hard-codes
# /run/lock/snap-deploy (fixed, administrator-owned, no env override). This
# macOS harness has no /run, so the COPIED install.sh gets one line retargeted
# at the fake lock dir. The script under test (and $DEPLOY_DIR/install.sh)
# itself is never modified.
if [ "${REMOTE##*/}" = install.sh ]; then
  sed -e "s|^LOCK_DIR=/run/lock/snap-deploy$|LOCK_DIR=$FAKE_ROOT/lock|" -e '/is not root-owned/d' "$REMOTE" > "$REMOTE.lockpatch" && mv "$REMOTE.lockpatch" "$REMOTE"
fi
EOF
  cat > "$STUB/systemctl" <<'EOF'
#!/bin/sh
STATE="$FAKE_ROOT/svc_state"
case "$1" in
  show)
    case "$3" in
      KillSignal) echo "${STUB_KILL_SIGNAL:-2}"; exit 0 ;;
      ExecStart) echo "{ path=${STUB_EXEC_START:-$INSTALL_DIR/$BINARY_NAME} ; argv[]=$INSTALL_DIR/$BINARY_NAME ; ignore_errors=no }"; exit 0 ;;
      ActiveState)
        if [ -f "$FAKE_ROOT/deactivate_stuck" ]; then echo deactivating; exit 0; fi
        if [ -f "$FAKE_ROOT/deactivate_delay" ]; then
          C="$FAKE_ROOT/delay_count"; n=$(cat "$C" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$C"
          if [ "$n" -lt 3 ]; then echo deactivating; exit 0; fi
        fi
        case "$(cat "$STATE" 2>/dev/null)" in running) echo active ;; *) echo inactive ;; esac
        exit 0 ;;
      *) exit 1 ;;
    esac ;;
  is-active) [ "$(cat "$STATE" 2>/dev/null)" = running ] && exit 0 || exit 3 ;;
  is-enabled)
    [ -n "${STUB_IS_ENABLED_FAIL:-}" ] && exit 1
    # Post-enable modes: after a successful enable, report disabled /
    # query-fail / mismatch instead of enabled (real rc semantics).
    echo $(( $(cat "$FAKE_ROOT/is_enabled_count" 2>/dev/null || echo 0) + 1 )) > "$FAKE_ROOT/is_enabled_count"
    if [ "$(cat "$FAKE_ROOT/is_enabled_count")" -eq 2 ]; then
      case "${STUB_POST_ENABLE_MODE:-}" in
        disabled) echo disabled; exit 1 ;;
        fail) exit 1 ;;
        mismatch) echo masked; exit 1 ;;
      esac
    fi
    if [ -f "$FAKE_ROOT/svc_enabled" ]; then v="$(cat "$FAKE_ROOT/svc_enabled")"; echo "$v"; [ "$v" = enabled ] && exit 0 || exit 1; else echo "${STUB_ENABLED:-enabled}"; exit 0; fi ;;
  enable) [ -n "${STUB_ENABLE_FAIL:-}" ] && exit 1; echo enabled > "$FAKE_ROOT/svc_enabled"; echo $(( $(cat "$FAKE_ROOT/enable_count" 2>/dev/null || echo 0) + 1 )) > "$FAKE_ROOT/enable_count"; exit 0 ;;
  disable) [ -n "${STUB_DISABLE_FAIL:-}" ] && exit 1; echo disabled > "$FAKE_ROOT/svc_enabled"; echo $(( $(cat "$FAKE_ROOT/disable_count" 2>/dev/null || echo 0) + 1 )) > "$FAKE_ROOT/disable_count"; exit 0 ;;
  stop)
    if [ -f "$FAKE_ROOT/refuse_stop" ]; then
      n=$(cat "$FAKE_ROOT/stop_count" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$FAKE_ROOT/stop_count"
      [ "$n" -ge 2 ] && exit 1
    fi
    echo stopped > "$STATE" ;;
  start)
    if [ -f "$FAKE_ROOT/health_fail" ]; then echo stopped > "$STATE"; else echo running > "$STATE"; fi ;;
  restart) echo x >> "$FAKE_ROOT/restart_count"; echo running > "$STATE" ;;
esac

EOF
  cat > "$STUB/_flock.py" <<'PYEOF'
# flock stub backend: real flock(2) semantics via fcntl, for both forms:
#   flock [-n] <file> [cmd ...]  — lock the file, run cmd (or hold stdin)
#   flock [-n] <fd>              — lock the caller's inherited fd and exit;
#     the lock persists because the caller's own fd (shared open file
#     description) stays open for its lifetime (install.sh uses this form).
import fcntl, os, subprocess, sys
args = sys.argv[1:]
nb = False
while args and args[0] in ("-n", "-x", "-u", "-s"):
    if args[0] == "-n":
        nb = True
    args = args[1:]
if not args:
    sys.exit(0)
target = args[0]
rest = args[1:]
if target.isdigit():
    try:
        fcntl.flock(int(target), fcntl.LOCK_EX | (fcntl.LOCK_NB if nb else 0))
    except OSError:
        sys.exit(1)
    sys.exit(0)
fd = os.open(target, os.O_RDWR | os.O_CREAT, 0o666)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | (fcntl.LOCK_NB if nb else 0))
except OSError:
    sys.exit(1)
if rest:
    sys.exit(subprocess.call(rest))
sys.stdin.read()
PYEOF
  cat > "$STUB/flock" <<'EOF'
#!/bin/sh
# flock stub: real flock(2) via python3 (macOS has no flock(1)). Handles
# `flock [-n] <file> [cmd ...]` and the fd form `flock [-n] <fd>` used by
# install.sh's in-process locking.
if ! command -v python3 >/dev/null 2>&1; then
  echo "flock stub requires python3" >&2; exit 127
fi
exec python3 "$(dirname "$0")/_flock.py" "$@"
EOF

  # gcloud stub: `config get-value account`, `compute start-iap-tunnel`
  # (background listener), plus legacy `compute ssh`/`compute scp`.
  cat > "$STUB/gcloud" <<'EOF'
#!/bin/bash
if [ "$1" = config ]; then
  if [ "$2" = get-value ] && [ "$3" = account ]; then echo "fake-user@example.com"; exit 0; fi
  exit 1
fi
[ "$1" = compute ] || exit 1
sub="$2"; shift 2
if [ "$sub" = start-iap-tunnel ]; then
  _port=""
  for _arg in "$@"; do
    case "$_arg" in --local-host-port=127.0.0.1:*) _port="${_arg##*:}" ;; esac
  done
  echo "gcloud start-iap-tunnel instance=${1} tunnel=1" >> "$FAKE_ROOT/gcloud_calls"
  python3 -c 'import socket, sys, time; s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(1); time.sleep(60)' "$_port" >/dev/null 2>&1 &
  exit 0
fi
positional=()
command_str=""
tunnel=0
while [ $# -gt 0 ]; do
  case "$1" in
    --tunnel-through-iap) tunnel=1; shift ;;
    --project=*|--zone=*|--quiet) shift ;;
    --command) command_str="$2"; shift 2 ;;
    --command=*) command_str="${1#--command=}"; shift ;;
    *) positional+=("$1"); shift ;;
  esac
done
echo "gcloud $sub instance=${positional[0]} tunnel=$tunnel" >> "$FAKE_ROOT/gcloud_calls"
case "$sub" in
  ssh)
    [ -n "$command_str" ] || exit 1
    exec bash -c "$command_str" ;;
  scp)
    dst="${positional[1]}"
    cp "${positional[0]}" "${dst#*:}"
    # Same test-side lock-dir injection as the scp stub: retarget the copied
    # install.sh's fixed lock dir at the fake root (and drop the root-owned
    # dir check, which a macOS harness cannot satisfy).
    remote="${dst#*:}"
    if [ "${remote##*/}" = install.sh ]; then
      sed -e "s|^LOCK_DIR=/run/lock/snap-deploy$|LOCK_DIR=$FAKE_ROOT/lock|" -e '/is not root-owned/d' "$remote" > "$remote.lockpatch" && mv "$remote.lockpatch" "$remote"
    fi ;;
  *) exit 1 ;;
esac

EOF
  chmod +x "$STUB/gcloud"

  # sudo stub: records invocations, then execs the command unchanged.
  cat > "$STUB/sudo" <<'EOF'
#!/bin/bash
echo "sudo $*" >> "$FAKE_ROOT/sudo_calls"
exec "$@"
EOF
  chmod +x "$STUB/sudo"
  cat > "$STUB/sha256sum" <<'EOF'
#!/bin/sh
exec shasum -a 256 "$@"
EOF
  # file stub: STUB_FILE_OUT forces the output (the harness cannot easily
  # produce real ELF binaries on macOS); otherwise delegate to the system file.
  cat > "$STUB/file" <<'EOF'
#!/bin/sh
if [ -n "${STUB_FILE_OUT:-}" ]; then echo "$STUB_FILE_OUT"; exit 0; fi
exec /usr/bin/file "$@"
EOF
  # mv stub: strips GNU-only flags the platform mv may lack (-T), and can
  # simulate an interruption exactly at the final atomic replace.
  cat > "$STUB/mv" <<'EOF'
#!/bin/bash
fail_t="${STUB_FAIL_MV_T:-}"
# -T is GNU-only (macOS mv lacks it): honor STUB_FAIL_MV_T, then drop it so
# the exec is portable. "$@" is otherwise preserved verbatim.
args=()
for a in "$@"; do
  if [ "$a" = "-T" ]; then
    [ "$fail_t" = 1 ] && exit 1
    continue
  fi
  args+=("$a")
done
src=""; dst=""
for a in "${args[@]}"; do
  case "$a" in -*) continue ;; esac
  if [ -z "$src" ]; then src="$a"; else dst="$a"; fi
done
# GNU-coreutils fidelity: refuse a move where src and dst are the SAME file
# (same device+inode). macOS mv allows it; Linux mv refuses. Without this the
# harness cannot catch backup-link collisions like the one a real Debian VM
# integration run exposed (stale .prev sharing the live inode).
if [ -n "$src" ] && [ -n "$dst" ] && [ "$src" != "$dst" ] && [ -e "$src" ] && [ -e "$dst" ]; then
  s="$(stat -c '%d:%i' "$src" 2>/dev/null || stat -f '%d:%i' "$src")"
  d="$(stat -c '%d:%i' "$dst" 2>/dev/null || stat -f '%d:%i' "$dst")"
  if [ "$s" = "$d" ]; then echo "mv: '$src' and '$dst' are the same file" >&2; exit 1; fi
fi
exec /bin/mv "${args[@]}"
EOF
  # chmod stub: STUB_CHMOD_FAIL=1 fails the mandatory staging-root chmod 700.
  cat > "$STUB/chmod" <<'EOF'
#!/bin/sh
if [ "${STUB_CHMOD_FAIL:-}" = 1 ] && [ "$1" = 700 ]; then exit 1; fi
exec /bin/chmod "$@"
EOF
  chmod +x "$STUB"/*
  export PATH="$STUB:$PATH"

  git init -q --bare "$FAKE_ROOT/origin.git"
  git clone -q "$FAKE_ROOT/origin.git" "$FAKE_ROOT/work" 2>/dev/null
  cd "$FAKE_ROOT/work" || exit 1
  git config user.email t@t; git config user.name t
  echo init > f; git add f; git commit -qm init; git branch -M main -q
  git push -q origin main
  MERGED_SHA="$(git rev-parse HEAD)"
  git checkout -q -b feat
  echo unmerged > g; git add g; git commit -qm unmerged
  UNMERGED_SHA="$(git rev-parse HEAD)"
  git checkout -q main
}

run_deploy() { # run_deploy <bin-content> <sha> — env defaults for the fake runtime VM
  TRADER_HOST=fake SSH_TRANSPORT="${SSH_TRANSPORT:-ssh}" GCP_PROJECT="${GCP_PROJECT:-}" GCP_ZONE="${GCP_ZONE:-}" \
  SNAP_SSH_USER="${SNAP_SSH_USER-operator}" \
  SNAP_SSH_KEY_FILE="$FAKE_ROOT/id_ed25519" \
  REMOTE_SUDO="${REMOTE_SUDO:-}" REMOTE_STAGING_ROOT="${REMOTE_STAGING_ROOT:-$FAKE_ROOT/staging}" \
  STUB_FAIL_MV_T="${STUB_FAIL_MV_T:-}" STUB_CHMOD_FAIL="${STUB_CHMOD_FAIL:-}" STUB_CRASH_INSTALL="${STUB_CRASH_INSTALL:-}" STUB_SILENT_INSTALL="${STUB_SILENT_INSTALL:-}" STUB_EXEC_START="${STUB_EXEC_START:-$FAKE_ROOT/opt/snap/snap-log-forwarder}" \
  REPO_DIR="$FAKE_ROOT/work" \
  INSTALL_DIR="$FAKE_ROOT/opt/snap" SERVICE_NAME=svc \
  BINARY_NAME=snap-log-forwarder DRAIN_TIMEOUT_SECS="${DRAIN_TIMEOUT_SECS_OVERRIDE:-1}" HEALTH_CHECK_SECS=1 \
  DEPLOY_LOG="$FAKE_ROOT/deploy.log" STUB_BIN_CONTENT="${1:-NEWBIN}" \
  STUB_TAMPER_ORIGINAL="${STUB_TAMPER_ORIGINAL:-}" \
  PREBUILT_BIN="${PREBUILT_BIN:-}" PREBUILT_MANIFEST="${PREBUILT_MANIFEST:-}" \
  bash "$DEPLOY_DIR/deploy.sh" "$2" ${3:-}
}

# elf_fixture <path> <etype 1=REL|2=EXEC|3=DYN> <machine dec 62=x86-64> <interp 0|1>
# Writes a minimal but structurally valid ELF64 header (plus one PT_INTERP
# program header when interp=1) so deploy.sh's header gate parses REAL bytes.
elf_fixture() {
  local path="$1" etype="$2" machine="$3" interp="$4"
  local m_lo m_hi et_lo
  m_lo=$(printf '%03o' $((machine & 255))); m_hi=$(printf '%03o' $(((machine >> 8) & 255)))
  et_lo=$(printf '%03o' "$etype")
  {
    printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000'
    printf "\\$et_lo\000\\$m_lo\\$m_hi"
    printf '\001\000\000\000'
    printf '\000\000\000\000\000\000\000\000'
    if [ "$interp" = 1 ]; then printf '\100\000\000\000\000\000\000\000'; else printf '\000\000\000\000\000\000\000\000'; fi
    printf '\000\000\000\000\000\000\000\000'
    printf '\000\000\000\000'
    printf '\100\000\070\000'
    if [ "$interp" = 1 ]; then printf '\001\000'; else printf '\000\000'; fi
    printf '\000\000\000\000\000\000'
  } > "$path"
  if [ "$interp" = 1 ]; then
    { printf '\003\000\000\000\170\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\034\000\000\000\000\000\000\000\034\000\000\000\000\000\000\000\004\000\000\000\100\000\000\000\000\000\000\000'
      printf '/lib64/ld-linux-x86-64.so.2\0'; } >> "$path"
  fi
}

# mk_prebuilt — create a prebuilt artifact + a VALID trusted manifest bound to
# $MERGED_SHA; exports PREBUILT_BIN/PREBUILT_MANIFEST and a STUB_FILE_OUT.
# Default fixture: an x86-64 PIE (accepted kind). Override with FIX_ETYPE /
# FIX_MACHINE / FIX_INTERP / FIX_FILE_OUT for rejection fixtures.
mk_prebuilt() {
  elf_fixture "$FAKE_ROOT/artifact" "${FIX_ETYPE:-3}" "${FIX_MACHINE:-62}" "${FIX_INTERP:-1}"
  PREBUILT_BIN="$FAKE_ROOT/artifact" PREBUILT_MANIFEST="$FAKE_ROOT/manifest"; export PREBUILT_BIN PREBUILT_MANIFEST
  _sum="$(shasum -a 256 "$FAKE_ROOT/artifact" | awk '{print $1}')"
  cat > "$FAKE_ROOT/manifest" <<EOF
GIT_SHA=$MERGED_SHA
ARTIFACT_SHA256=$_sum
ARCH=x86-64
OS=Linux
RUSTC=rustc 1.99.0 (test)
CARGO=cargo 1.99.0 (test)
BUILDER=tester@builder
BUILT_AT=2026-12-09T00:00:00Z
TESTS=cargo test --locked -- --test-threads=1: 43 passed, 0 failed
BUILD_ELAPSED_S=110
TEST_ELAPSED_S=95
EOF
  # file(1) stub output format matches `file -b` (content only, no filename).
  STUB_FILE_OUT="${FIX_FILE_OUT:-ELF 64-bit LSB pie executable, x86-64, version 1 (SYSV), dynamically linked, interpreter /lib64/ld-linux-x86-64.so.2}"; export STUB_FILE_OUT
}

echo "== syntax =="
for f in "$DEPLOY_DIR/deploy.sh" "$DEPLOY_DIR/install.sh"; do
  bash -n "$f" && check "bash -n $(basename "$f")" 0 0 || check "bash -n $(basename "$f")" 0 1
done
command -v shellcheck >/dev/null 2>&1 && { shellcheck -S warning -x "$DEPLOY_DIR/deploy.sh" "$DEPLOY_DIR/install.sh" >/dev/null 2>&1 && check "shellcheck (warnings)" 0 0 || check "shellcheck (warnings)" 0 1; } || echo "  skip shellcheck (not installed)"


echo "== T1: unmerged SHA is refused =="
setup
OUT="$(run_deploy x "$UNMERGED_SHA" 2>&1)"; RC=$?
check "exit code" 2 $RC
case "$OUT" in *"refusing to deploy"*) check "refusal message" yes yes ;; *) check "refusal message" yes no ;; esac

echo "== T2: checksum mismatch aborts before stopping the service =="
setup
mkdir -p "$FAKE_ROOT/opt/snap/staging"
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
printf 'BAD' > "$FAKE_ROOT/opt/snap/staging/snap-log-forwarder.new"
printf '0000000000000000000000000000000000000000000000000000000000000000  snap-log-forwarder.new\n' > "$FAKE_ROOT/opt/snap/staging/snap-log-forwarder.new.sha256"
sed -e "s|^LOCK_DIR=/run/lock/snap-deploy$|LOCK_DIR=$FAKE_ROOT/lock|" -e '/is not root-owned/d' "$DEPLOY_DIR/install.sh" > "$FAKE_ROOT/install.test.sh"
OUT="$(INSTALL_DIR="$FAKE_ROOT/opt/snap" SERVICE_NAME=svc BINARY_NAME=snap-log-forwarder STAGING_DIR="$FAKE_ROOT/opt/snap/staging" bash "$FAKE_ROOT/install.test.sh" abc123 2>&1)"; RC=$?
check "exit code" 1 $RC
case "$OUT" in *"checksum mismatch"*) check "mismatch message" yes yes ;; *) check "mismatch message" yes no ;; esac
check "service still running" running "$(cat "$FAKE_ROOT/svc_state")"
check "live binary untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"

echo "== T3: health-check failure rolls back to previous binary =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
touch "$FAKE_ROOT/health_fail"
OUT="$(run_deploy NEWBIN2 "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 1 $RC
check "rolled back to OLD" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check "service running after rollback" running "$(cat "$FAKE_ROOT/svc_state")"
case "$(cat "$FAKE_ROOT/deploy.log")" in *"deploy FAILED stage=install"*"rollback=restored"*) check "deploy.log records install failure + rollback=restored" yes yes ;; *) check "deploy.log records install failure + rollback=restored" yes no ;; esac

echo "== T4: happy path installs, keeps .prev, logs audit entry =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
OUT="$(run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 0 $RC
check "live binary is NEWBIN" NEWBIN "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check ".prev kept as OLD" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder.prev")"
case "$(cat "$FAKE_ROOT/deploy.log")" in *"deploy OK sha="*"rollback=none"*) check "deploy.log audit entry + rollback=none" yes yes ;; *) check "deploy.log audit entry + rollback=none" yes no ;; esac
check "service running" running "$(cat "$FAKE_ROOT/svc_state")"

echo "== T4b: adversarial REMOTE_STAGING_ROOT (space + \$(touch)) is data, not code =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
export REMOTE_STAGING_ROOT="$FAKE_ROOT/stage dir \$(touch $FAKE_ROOT/pwned)"
OUT="$(run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?; unset REMOTE_STAGING_ROOT
check "adversarial staging root: exit code" 0 $RC
check "adversarial staging root: live binary is NEWBIN" NEWBIN "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
[ -e "$FAKE_ROOT/pwned" ] && check "adversarial staging root: injection not executed" no yes || check "adversarial staging root: injection not executed" no no

echo "== T5: first install failure (no .prev) leaves no broken binary running =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo running > "$FAKE_ROOT/svc_state"
touch "$FAKE_ROOT/health_fail"
OUT="$(run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 1 $RC
check "service stopped, not serving broken binary" stopped "$(cat "$FAKE_ROOT/svc_state")"
check "bad binary quarantined to .failed" yes "$([ -f "$FAKE_ROOT/opt/snap/snap-log-forwarder.failed" ] && echo yes || echo no)"
case "$OUT" in *"no previous binary"*) check "explains no rollback target" yes yes ;; *) check "explains no rollback target" yes no ;; esac
case "$(cat "$FAKE_ROOT/deploy.log")" in *"rollback=first_install_stopped"*) check "audit records first_install_stopped" yes yes ;; *) check "audit records first_install_stopped" yes no ;; esac
echo "== T5b: enable-state capture/restore (direct install.sh) =="
# Helper: stage a NEWBIN binary with a correct checksum, run install.test.sh.
stage_newbin() {
  mkdir -p "$FAKE_ROOT/opt/snap/staging"
  printf 'NEWBIN' > "$FAKE_ROOT/opt/snap/staging/snap-log-forwarder.new"
  (cd "$FAKE_ROOT/opt/snap/staging" && shasum -a 256 snap-log-forwarder.new | awk '{print $1"  snap-log-forwarder.new"}' > snap-log-forwarder.new.sha256)
  sed -e "s|^LOCK_DIR=/run/lock/snap-deploy$|LOCK_DIR=$FAKE_ROOT/lock|" -e '/is not root-owned/d' "$DEPLOY_DIR/install.sh" > "$FAKE_ROOT/install.test.sh"
}
run_install() { INSTALL_DIR="$FAKE_ROOT/opt/snap" SERVICE_NAME=svc BINARY_NAME=snap-log-forwarder STAGING_DIR="$FAKE_ROOT/opt/snap/staging" bash "$FAKE_ROOT/install.test.sh" abc123 2>&1; }

setup; mkdir -p "$FAKE_ROOT/opt/snap"; echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"; echo disabled > "$FAKE_ROOT/svc_enabled"; touch "$FAKE_ROOT/health_fail"; stage_newbin
OUT="$(run_install)"; RC=$?
check "disabled+health-fail exit" 1 $RC
check "disabled+health-fail rolled back" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check "disabled+health-fail stays disabled (no enable on health fail)" disabled "$(cat "$FAKE_ROOT/svc_enabled")"

setup; mkdir -p "$FAKE_ROOT/opt/snap"; echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"; echo disabled > "$FAKE_ROOT/svc_enabled"; stage_newbin
OUT="$(run_install)"; RC=$?
check "disabled+healthy exit" 0 $RC
check "disabled+healthy becomes enabled" enabled "$(cat "$FAKE_ROOT/svc_enabled")"

setup; mkdir -p "$FAKE_ROOT/opt/snap"; echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"; echo enabled > "$FAKE_ROOT/svc_enabled"; touch "$FAKE_ROOT/health_fail"; stage_newbin
OUT="$(run_install)"; RC=$?
check "enabled+health-fail exit" 1 $RC
check "enabled+health-fail stays enabled" enabled "$(cat "$FAKE_ROOT/svc_enabled")"

setup; mkdir -p "$FAKE_ROOT/opt/snap"; echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"; echo disabled > "$FAKE_ROOT/svc_enabled"; stage_newbin
OUT="$(STUB_ENABLE_FAIL=1 run_install)"; RC=$?
check "enable-fail exit" 1 $RC
check "enable-fail rolled back" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check "enable-fail stays disabled" disabled "$(cat "$FAKE_ROOT/svc_enabled")"

# Post-enable verify: disabled initially, enable succeeds but verify
# reports disabled (rc 1) -> rollback must disable again, restore OLD.
for mode in disabled fail mismatch; do
  setup; mkdir -p "$FAKE_ROOT/opt/snap"; echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
  echo running > "$FAKE_ROOT/svc_state"; echo disabled > "$FAKE_ROOT/svc_enabled"; stage_newbin
  OUT="$(STUB_POST_ENABLE_MODE=$mode run_install)"; RC=$?
  check "post-enable $mode exit" 1 $RC
  check "post-enable $mode rolled back" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
  check "post-enable $mode stays disabled" disabled "$(cat "$FAKE_ROOT/svc_enabled")"
  check "post-enable $mode disable called once" 1 "$(cat "$FAKE_ROOT/disable_count" 2>/dev/null || echo 0)"
  check "post-enable $mode enable called once" 1 "$(cat "$FAKE_ROOT/enable_count" 2>/dev/null || echo 0)"
done
# Post-enable verify: initially enabled, verify reports disabled/query-fail
# -> rollback must NOT disable (prior state preserved, disable_count 0).
for mode in disabled fail mismatch; do
  setup; mkdir -p "$FAKE_ROOT/opt/snap"; echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
  echo running > "$FAKE_ROOT/svc_state"; echo enabled > "$FAKE_ROOT/svc_enabled"; stage_newbin
  OUT="$(STUB_POST_ENABLE_MODE=$mode run_install)"; RC=$?
  check "enabled post-verify $mode exit" 1 $RC
  check "enabled post-verify $mode rolled back" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
  check "enabled post-verify $mode stays enabled" enabled "$(cat "$FAKE_ROOT/svc_enabled")"
  check "enabled post-verify $mode disable never called" 0 "$(cat "$FAKE_ROOT/disable_count" 2>/dev/null || echo 0)"
  check "enabled post-verify $mode enable never called" 0 "$(cat "$FAKE_ROOT/enable_count" 2>/dev/null || echo 0)"
done
# Initial capture: disabled with real rc 1 (stub now exits 1 for disabled
# only post-enable; initial disabled file still returns rc 0 in stub, so
# also assert healthy disabled path enables exactly once).
setup; mkdir -p "$FAKE_ROOT/opt/snap"; echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"; echo disabled > "$FAKE_ROOT/svc_enabled"; stage_newbin
OUT="$(run_install)"; RC=$?
check "disabled healthy enable count" 1 "$(cat "$FAKE_ROOT/enable_count" 2>/dev/null || echo 0)"
check "disabled healthy disable count" 0 "$(cat "$FAKE_ROOT/disable_count" 2>/dev/null || echo 0)"

setup; mkdir -p "$FAKE_ROOT/opt/snap"; echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"; stage_newbin
OUT="$(STUB_IS_ENABLED_FAIL=1 run_install)"; RC=$?
check "is-enabled query-fail exit" 1 $RC
check "is-enabled query-fail live untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check "is-enabled query-fail service still running" running "$(cat "$FAKE_ROOT/svc_state")"

setup; mkdir -p "$FAKE_ROOT/opt/snap"; echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"; echo masked > "$FAKE_ROOT/svc_enabled"; stage_newbin
OUT="$(run_install)"; RC=$?
check "masked state exit" 1 $RC
check "masked state live untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"


echo "== T6: unit KillSignal mismatch aborts before stopping the service =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
export STUB_KILL_SIGNAL=SIGKILL
OUT="$(run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
unset STUB_KILL_SIGNAL
check "exit code" 1 $RC
case "$OUT" in *"KillSignal"*) check "names the signal problem" yes yes ;; *) check "names the signal problem" yes no ;; esac
check "service still running" running "$(cat "$FAKE_ROOT/svc_state")"
check "live binary untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"

echo "== T7: per-run staging isolates artifacts =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
OUT="$(run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 0 $RC
STAGED_DIRS="$(find "$FAKE_ROOT/staging" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
check "run staging dir is cleaned up after deploy" 0 "$STAGED_DIRS"
LEGACY_DIRS="$(find "$FAKE_ROOT/opt/snap/staging" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
check "no staging dirs left under root-owned INSTALL_DIR" 0 "$LEGACY_DIRS"
[ -d "$FAKE_ROOT/staging" ] \
  && check "staging root is created under the user-writable root" yes yes || check "staging root is created under the user-writable root" yes no

echo "== T6b: string-form KillSignal (SIGINT) is also accepted =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
export STUB_KILL_SIGNAL=SIGINT
OUT="$(run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
unset STUB_KILL_SIGNAL
check "exit code" 0 $RC
check "live binary is NEWBIN" NEWBIN "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"

echo "== T8: delayed deactivation waits, then swaps =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
touch "$FAKE_ROOT/deactivate_delay"
export DRAIN_TIMEOUT_SECS_OVERRIDE=4
OUT="$(run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
unset DRAIN_TIMEOUT_SECS_OVERRIDE
check "exit code" 0 $RC
check "live binary is NEWBIN" NEWBIN "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check "waited through deactivating polls" yes "$([ "$(cat "$FAKE_ROOT/delay_count")" -ge 3 ] && echo yes || echo no)"

echo "== T9: stuck deactivation aborts with live binary untouched =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
touch "$FAKE_ROOT/deactivate_stuck"
OUT="$(run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 1 $RC
check "live binary untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
case "$OUT" in *"did not reach inactive"*) check "explains drain timeout" yes yes ;; *) check "explains drain timeout" yes no ;; esac
# Under intent semantics a unit arriving in `deactivating` is not ours to
# restart: no swap happened, so rollback restores the audit as `restored`
# with zero restart attempts.
check "no restart attempted for unit we did not stop" 0 "$(cat "$FAKE_ROOT/restart_count" 2>/dev/null || echo 0)"
case "$(cat "$FAKE_ROOT/deploy.log")" in *"rollback=restored"*) check "audit records rollback=restored" yes yes ;; *) check "audit records rollback=restored" yes no ;; esac

echo "== T10: refused cleanup stop demands operator action =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo running > "$FAKE_ROOT/svc_state"
touch "$FAKE_ROOT/health_fail" "$FAKE_ROOT/refuse_stop"
OUT="$(run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 1 $RC
case "$OUT" in *"operator action required"*) check "demands operator action" yes yes ;; *) check "demands operator action" yes no ;; esac
case "$(cat "$FAKE_ROOT/deploy.log")" in *"rollback=failed"*) check "audit records rollback=failed" yes yes ;; *) check "audit records rollback=failed" yes no ;; esac

echo "== T11: already-deactivating unit waits for inactive before swap =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
# No svc_state: is-active would report false, but ActiveState is deactivating
# for the first two polls (out-of-band stop already in progress).
touch "$FAKE_ROOT/deactivate_delay"
export DRAIN_TIMEOUT_SECS_OVERRIDE=4
OUT="$(run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
unset DRAIN_TIMEOUT_SECS_OVERRIDE
check "exit code" 0 $RC
check "live binary is NEWBIN" NEWBIN "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check "waited through deactivating polls" yes "$([ "$(cat "$FAKE_ROOT/delay_count" 2>/dev/null || echo 0)" -ge 3 ] 2>/dev/null && echo yes || echo no)"

echo "== T12: rollback stops failed process before restoring (initially inactive) =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
# Service starts stopped; deploy starts it, health check fails, rollback must
# stop the failed new process and confirm inactive before restoring OLD.
export HEALTH_CHECK_CMD=false
OUT="$(run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
unset HEALTH_CHECK_CMD
check "exit code" 1 $RC
check "live binary restored to OLD" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check "failed process stopped, not left running" stopped "$(cat "$FAKE_ROOT/svc_state")"
case "$(cat "$FAKE_ROOT/deploy.log")" in *"rollback=restored"*) check "audit records rollback=restored" yes yes ;; *) check "audit records rollback=restored" yes no ;; esac

echo "== T13: initially-deactivating unit stays stopped after rollback =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
# Operator stop in progress (deactivating, is-active would say false) plus a
# failing deploy: rollback must restore OLD but NOT restart the service.
touch "$FAKE_ROOT/deactivate_delay" "$FAKE_ROOT/health_fail"
export DRAIN_TIMEOUT_SECS_OVERRIDE=4
OUT="$(run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
unset DRAIN_TIMEOUT_SECS_OVERRIDE
check "exit code" 1 $RC
check "live binary restored to OLD" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check "operator's stop respected (service stays stopped)" stopped "$(cat "$FAKE_ROOT/svc_state")"
case "$(cat "$FAKE_ROOT/deploy.log")" in *"rollback=restored"*) check "audit records rollback=restored" yes yes ;; *) check "audit records rollback=restored" yes no ;; esac

echo "== T14: gcp_iap transport deploys through an IAP tunnel + plain ssh/scp =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo stopped > "$FAKE_ROOT/svc_state"
SSH_TRANSPORT=gcp_iap GCP_PROJECT=fake-project GCP_ZONE=us-test-1a \
  run_deploy NEWBIN "$MERGED_SHA" >/dev/null 2>&1
RC=$?
check "exit code" 0 $RC
check "live binary is NEWBIN" NEWBIN "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
[ "$(grep -c 'gcloud start-iap-tunnel instance=fake tunnel=1' "$FAKE_ROOT/gcloud_calls" 2>/dev/null || true)" -ge 2 ] \
  && check "opened IAP tunnels (no gcloud ssh/scp)" yes yes || check "opened IAP tunnels (no gcloud ssh/scp)" yes no
! grep -Eq 'gcloud (ssh|scp) ' "$FAKE_ROOT/gcloud_calls" 2>/dev/null \
  && check "never used gcloud ssh/scp (key-publishing)" yes yes || check "never used gcloud ssh/scp (key-publishing)" yes no
case "$(cat "$FAKE_ROOT/deploy.log")" in *"rollback=none"*) check "audit records rollback=none" yes yes ;; *) check "audit records rollback=none" yes no ;; esac
grep -Fq "HostKeyAlias=fake-project-us-test-1a-fake" "$FAKE_ROOT/ssh_calls" \
  && check "ssh uses stable HostKeyAlias" yes yes || check "ssh uses stable HostKeyAlias" yes no
grep -Fq "HostKeyAlias=fake-project-us-test-1a-fake" "$FAKE_ROOT/scp_calls" \
  && check "scp uses stable HostKeyAlias" yes yes || check "scp uses stable HostKeyAlias" yes no
grep -Fq "operator@127.0.0.1" "$FAKE_ROOT/ssh_calls" \
  && check "ssh uses explicit SNAP_SSH_USER" yes yes || check "ssh uses explicit SNAP_SSH_USER" yes no
SNAP_SSH_USER='' SSH_TRANSPORT=gcp_iap GCP_PROJECT=fake-project GCP_ZONE=us-test-1a \
  run_deploy NEWBIN "$MERGED_SHA" >"$FAKE_ROOT/no-user.out" 2>&1
grep -Fq "clydemoreno_gmail_com@127.0.0.1" "$FAKE_ROOT/ssh_calls" \
  && check "gcp_iap without SNAP_SSH_USER uses fixed constant" yes yes || check "gcp_iap without SNAP_SSH_USER uses fixed constant" yes no
GCP_PROJECT='' SSH_TRANSPORT=gcp_iap run_deploy NEWBIN "$MERGED_SHA" >/dev/null 2>&1
check "gcp_iap without GCP_PROJECT exits 2" 2 $?

echo "== T15: unit ExecStart mismatch aborts before touching the service =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo active > "$FAKE_ROOT/svc_state"
STUB_EXEC_START=/usr/local/bin/snap-log-forwarder \
  run_deploy NEWBIN "$MERGED_SHA" >/dev/null 2>&1
RC=$?
check "exit code" 1 $RC
check "live binary untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check "service never stopped" active "$(cat "$FAKE_ROOT/svc_state")"
case "$(cat "$FAKE_ROOT/deploy.log")" in *"rollback=none"*) check "audit records rollback=none" yes yes ;; *) check "audit records rollback=none" yes no ;; esac

echo "== T16: privileged ops route through REMOTE_SUDO =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo stopped > "$FAKE_ROOT/svc_state"
REMOTE_SUDO=sudo run_deploy NEWBIN "$MERGED_SHA" >/dev/null 2>&1
RC=$?
check "exit code" 0 $RC
check "live binary is NEWBIN" NEWBIN "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
[ "$(grep -c '^sudo systemctl start' "$FAKE_ROOT/sudo_calls" 2>/dev/null || true)" -ge 1 ] \
  && check "systemctl start went through sudo" yes yes || check "systemctl start went through sudo" yes no
[ "$(grep -c '^sudo mv' "$FAKE_ROOT/sudo_calls" 2>/dev/null || true)" -ge 2 ] \
  && check "binary swap mv went through sudo" yes yes || check "binary swap mv went through sudo" yes no
[ "$(grep -c '^sudo systemctl show' "$FAKE_ROOT/sudo_calls" 2>/dev/null || true)" = 0 ] \
  && check "queries never use sudo" yes yes || check "queries never use sudo" yes no
[ "$(grep -c '^sudo cp' "$FAKE_ROOT/sudo_calls" 2>/dev/null || true)" -ge 1 ] \
  && check "prepared copy into INSTALL_DIR went through sudo" yes yes || check "prepared copy into INSTALL_DIR went through sudo" yes no
[ "$(find "$FAKE_ROOT/opt/snap" -maxdepth 1 -name '.snap-log-forwarder.prep.*' | wc -l | tr -d ' ')" = 0 ] \
  && check "no prepared temp file left behind" 0 0 || check "no prepared temp file left behind" 0 1

echo "== T17: root-owned destination fails prepare BEFORE the service is stopped =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo active > "$FAKE_ROOT/svc_state"
chmod 555 "$FAKE_ROOT/opt/snap"
REMOTE_SUDO=sudo run_deploy NEWBIN "$MERGED_SHA" >/dev/null 2>&1
RC=$?
chmod 755 "$FAKE_ROOT/opt/snap"
check "exit code" 1 $RC
check "live binary untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check "service never stopped" active "$(cat "$FAKE_ROOT/svc_state")"
[ "$(grep -c 'stage=install' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)" -ge 1 ] \
  && check "failure recorded as install stage with rollback=none" yes yes || check "failure recorded as install stage with rollback=none" yes no
check "no prepared temp file left behind" 0 "$(find "$FAKE_ROOT/opt/snap" -maxdepth 1 -name '.snap-log-forwarder.prep.*' | wc -l | tr -d ' ')"

echo "== T18: symlinked staging base is refused, nothing reaches the target =="
setup
mkdir -p "$FAKE_ROOT/opt/snap" "$FAKE_ROOT/evil"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo active > "$FAKE_ROOT/svc_state"
ln -s "$FAKE_ROOT/evil" "$FAKE_ROOT/staging"
run_deploy NEWBIN "$MERGED_SHA" >/dev/null 2>&1
RC=$?
check "exit code" 1 $RC
check "service never stopped" active "$(cat "$FAKE_ROOT/svc_state")"
check "nothing transferred through the symlink" 0 "$(find "$FAKE_ROOT/evil" -mindepth 1 | wc -l | tr -d ' ')"
[ "$(grep -c 'stage=transfer' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)" -ge 1 ] \
  && check "refusal recorded as transfer failure" yes yes || check "refusal recorded as transfer failure" yes no

echo "== T19: install lock serializes deploys (held lock -> clean refusal) =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo active > "$FAKE_ROOT/svc_state"
LOCK_KEY="$(printf '%s' "$(realpath "$FAKE_ROOT/opt/snap")/snap-log-forwarder" | sha256sum | cut -c1-32)"
mkdir -p "$FAKE_ROOT/lock"
LOCKF="$FAKE_ROOT/lock/snap-deploy-$LOCK_KEY.lock"
touch "$LOCKF"
flock "$LOCKF" sleep 30 & HOLDER=$!   # another deploy holds the keyed lock
sleep 0.3
run_deploy NEWBIN "$MERGED_SHA" >/dev/null 2>&1
RC=$?
check "locked deploy refused" 1 $RC
check "live binary untouched while locked" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check "service never stopped while locked" active "$(cat "$FAKE_ROOT/svc_state")"
[ "$(grep -c 'deploy FAILED stage=install' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)" -ge 1 ] \
  && check "locked refusal recorded as install failure" yes yes || check "locked refusal recorded as install failure" yes no
[ "$(grep -c 'stage=install.*rollback=none' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)" -ge 1 ] \
  && check "lock refusal audited as confirmed no-op" yes yes || check "lock refusal audited as confirmed no-op" yes no
kill "$HOLDER" 2>/dev/null || true; wait "$HOLDER" 2>/dev/null || true
run_deploy NEWBIN "$MERGED_SHA" >/dev/null 2>&1
RC=$?
check "deploy after lock release succeeded" 0 $RC
check "live binary is NEWBIN" NEWBIN "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
[ "$(grep -c 'deploy OK' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)" = 1 ] \
  && check "exactly one deploy logged OK" 1 1 || check "exactly one deploy logged OK" 1 0
check "no run dirs left after cleanup" 0 "$(find "$FAKE_ROOT/staging" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"

echo "== T20: invalid SSH_TRANSPORT is rejected before build or any remote call =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo active > "$FAKE_ROOT/svc_state"
SSH_TRANSPORT=bogus run_deploy NEWBIN "$MERGED_SHA" >/dev/null 2>&1
RC=$?
check "live run exit code" 2 $RC
check "live run invoked no cargo" 0 "$(cat "$FAKE_ROOT/cargo_calls" 2>/dev/null | wc -l | tr -d ' ')"
check "live run left no deploy.log" no "$( [ -f "$FAKE_ROOT/deploy.log" ] && echo yes || echo no )"
rm -f "$FAKE_ROOT/cargo_calls"
SSH_TRANSPORT=bogus run_deploy NEWBIN "$MERGED_SHA" --dry-run >/dev/null 2>&1
RC=$?
check "dry-run exit code" 2 $RC
check "dry-run invoked no cargo" 0 "$(cat "$FAKE_ROOT/cargo_calls" 2>/dev/null | wc -l | tr -d ' ')"
check "dry-run left the service running" active "$(cat "$FAKE_ROOT/svc_state")"

echo "== T21: staging chmod failure aborts before any transfer =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo active > "$FAKE_ROOT/svc_state"
STUB_CHMOD_FAIL=1 run_deploy NEWBIN "$MERGED_SHA" >/dev/null 2>&1
RC=$?
check "exit code" 1 $RC
check "nothing staged when chmod fails" 0 "$(find "$FAKE_ROOT/staging" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
check "service never stopped" active "$(cat "$FAKE_ROOT/svc_state")"
check "live binary untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
[ "$(grep -c 'deploy FAILED stage=transfer' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)" -ge 1 ] \
  && check "chmod failure recorded as transfer failure" yes yes || check "chmod failure recorded as transfer failure" yes no

echo "== T22: concurrent deploys to the same target serialize via the keyed lock =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
touch "$FAKE_ROOT/deactivate_delay"   # deploy A's drain polls slowly, holding the lock
export DRAIN_TIMEOUT_SECS_OVERRIDE=10
run_deploy NEWBIN "$MERGED_SHA" > "$FAKE_ROOT/a.log" 2>&1 &
A_PID=$!
sleep 1
REMOTE_STAGING_ROOT="$FAKE_ROOT/stagingB" run_deploy NEWBIN "$MERGED_SHA" > "$FAKE_ROOT/b.log" 2>&1
B_RC=$?
wait "$A_PID"
A_RC=$?
unset DRAIN_TIMEOUT_SECS_OVERRIDE
check "first deploy succeeded" 0 $A_RC
check "second deploy refused (lock held)" 1 $B_RC
check "live binary is NEWBIN" NEWBIN "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
[ "$(grep -c 'deploy OK' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)" = 1 ] \
  && check "exactly one deploy logged OK" 1 1 || check "exactly one deploy logged OK" 1 0
[ "$(grep -c 'deploy FAILED stage=install' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)" -ge 1 ] \
  && check "refusal recorded as install failure" yes yes || check "refusal recorded as install failure" yes no
check "competing deploy used a different staging root" yes "$( [ -d "$FAKE_ROOT/stagingB" ] && echo yes || echo no )"

echo "== T23: interruption just before the final rename leaves an executable live =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
STUB_FAIL_MV_T=1 run_deploy NEWBIN "$MERGED_SHA" >/dev/null 2>&1
RC=$?
check "exit code" 1 $RC
check "live binary still the old one" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check "live binary still executable" yes "$( [ -x "$FAKE_ROOT/opt/snap/snap-log-forwarder" ] && echo yes || echo no )"
check "backup .prev exists with old content" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder.prev" 2>/dev/null || echo MISSING)"
check "no prepared temp file left behind" 0 "$(find "$FAKE_ROOT/opt/snap" -name '.snap-log-forwarder.prep.*' 2>/dev/null | wc -l | tr -d ' ')"
check "rollback restored the service" running "$(cat "$FAKE_ROOT/svc_state")"

echo "== T24: ambiguous installer crash retains staging and audits rollback=unknown =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
OUT="$(STUB_CRASH_INSTALL=1 run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 1 $RC
case "$OUT" in *"retaining remote staging"*) check "retention warning emitted" yes yes ;; *) check "retention warning emitted" yes no ;; esac
[ "$(grep -c 'stage=install' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)" -ge 1 ] \
  && check "failure recorded at install stage" yes yes || check "failure recorded at install stage" yes no
check "no false success logged" 0 "$(grep -c 'deploy OK' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)"
check "staging retained on unknown outcome" 1 "$(find "$FAKE_ROOT/staging" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
check "staged binary evidence survives" yes "$(find "$FAKE_ROOT/staging" -name 'snap-log-forwarder.new' 2>/dev/null | head -1 | grep -q . && echo yes || echo no)"
check "service still running" running "$(cat "$FAKE_ROOT/svc_state")"
check "live binary untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"

echo "== T25: zero exit without a valid success marker is NOT success =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
OUT="$(STUB_SILENT_INSTALL=1 run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 1 $RC
check "no false success logged" 0 "$(grep -c 'deploy OK' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)"
[ "$(grep -c 'stage=install.*rollback=unknown' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)" -ge 1 ] \
  && check "audited FAILED rollback=unknown" yes yes || check "audited FAILED rollback=unknown" yes no
case "$OUT" in *"retaining remote staging"*) check "retention warning emitted" yes yes ;; *) check "retention warning emitted" yes no ;; esac
check "staging retained on unknown outcome" 1 "$(find "$FAKE_ROOT/staging" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
check "service still running" running "$(cat "$FAKE_ROOT/svc_state")"
check "live binary untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"

echo "== T26: inherited lock override / sentinel variables are rejected =="
setup
mkdir -p "$FAKE_ROOT/opt/snap" "$FAKE_ROOT/opt/snap/staging"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
for _v in SNAP_DEPLOY_LOCK_DIR SNAP_DEPLOY_LOCKED SNAP_DEPLOY_TEST_MODE; do
  OUT="$(env "$_v"=whatever INSTALL_DIR="$FAKE_ROOT/opt/snap" SERVICE_NAME=svc BINARY_NAME=snap-log-forwarder STAGING_DIR="$FAKE_ROOT/opt/snap/staging" bash "$DEPLOY_DIR/install.sh" abc123 2>&1)"; RC=$?
  check "$_v rejected (exit 1)" 1 $RC
  case "$OUT" in *"cannot be redirected"*) check "$_v rejection message" yes yes ;; *) check "$_v rejection message" yes no ;; esac
  check "$_v left service running" running "$(cat "$FAKE_ROOT/svc_state")"
  check "$_v left live binary untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
done

echo "== T27: stale .prev sharing the live inode does not block the next backup =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
# residue of a run killed between backup and rename: .prev is a hard link to
# the SAME inode as live; mv refuses same-file moves unless it is cleared first
ln "$FAKE_ROOT/opt/snap/snap-log-forwarder" "$FAKE_ROOT/opt/snap/snap-log-forwarder.prev"
echo running > "$FAKE_ROOT/svc_state"
OUT="$(run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 0 $RC
check "live binary is NEWBIN" NEWBIN "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check ".prev holds the old build" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder.prev")"
check "deploy logged OK" 1 "$(grep -c 'deploy OK' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)"

echo "== T28: PREBUILT_BIN with a manifest bound to the wrong SHA is refused =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
mk_prebuilt
sed -i.bak "s|^GIT_SHA=.*|GIT_SHA=0000000000000000000000000000000000000000|" "$FAKE_ROOT/manifest"
OUT="$(run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 2 $RC
case "$OUT" in *"does not match the deploy SHA"*) check "names the SHA mismatch" yes yes ;; *) check "names the SHA mismatch" yes no ;; esac
check "no cargo build in prebuilt mode" 0 "$(cat "$FAKE_ROOT/cargo_calls" 2>/dev/null | wc -l | tr -d ' ')"
check "service never stopped" running "$(cat "$FAKE_ROOT/svc_state")"
check "live binary untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"

echo "== T29: PREBUILT_BIN whose digest does not match the manifest is refused =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
mk_prebuilt
printf 'TAMPERED' >> "$FAKE_ROOT/artifact"
OUT="$(run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 2 $RC
case "$OUT" in *"does not match manifest ARTIFACT_SHA256"*) check "names the digest mismatch" yes yes ;; *) check "names the digest mismatch" yes no ;; esac
check "service never stopped" running "$(cat "$FAKE_ROOT/svc_state")"
check "live binary untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"

echo "== T30: PREBUILT_BIN with a non-x86-64 architecture is refused =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
mk_prebuilt
sed -i.bak "s|^ARCH=.*|ARCH=aarch64|" "$FAKE_ROOT/manifest"
OUT="$(run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "manifest aarch64 refused (exit 2)" 2 $RC
case "$OUT" in *"ARCH must be x86-64"*) check "names the arch problem" yes yes ;; *) check "names the arch problem" yes no ;; esac
# Manifest claims x86-64 but the artifact itself is not: the file(1) check must
# catch it even when the manifest lies.
mk_prebuilt
STUB_FILE_OUT="ELF 64-bit LSB pie executable, ARM aarch64" run_deploy '' "$MERGED_SHA" >/dev/null 2>&1
check "lying manifest + arm64 ELF refused" 2 $?
mk_prebuilt
STUB_FILE_OUT="Mach-O 64-bit executable arm64" run_deploy '' "$MERGED_SHA" >/dev/null 2>&1
check "non-ELF artifact refused" 2 $?
# Real file(1), no stub: a TEXT file whose NAME contains "ELF x86-64" must be
# refused — file -b reports content, so the filename cannot spoof the check.
# The digest is rebound to the spoof file so the arch check is what fires.
mk_prebuilt
printf 'this is definitely not an ELF binary' > "$FAKE_ROOT/ELF-x86-64-spoof"
_spoof_sum="$(shasum -a 256 "$FAKE_ROOT/ELF-x86-64-spoof" | awk '{print $1}')"
sed -i.bak "s|^ARTIFACT_SHA256=.*|ARTIFACT_SHA256=$_spoof_sum|" "$FAKE_ROOT/manifest"
OUT="$(PREBUILT_BIN="$FAKE_ROOT/ELF-x86-64-spoof"; unset STUB_FILE_OUT; run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "filename spoof (text file, real file(1)) refused" 2 $RC
case "$OUT" in *"not an ELF 64-bit"*) check "names the ELF problem" yes yes ;; *) check "names the ELF problem" yes no ;; esac
check "service never stopped across arch refusals" running "$(cat "$FAKE_ROOT/svc_state")"

echo "== T31: PREBUILT_BIN without a usable manifest is refused =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
mk_prebuilt
OUT="$(unset PREBUILT_MANIFEST; run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "no manifest env: exit 2" 2 $RC
case "$OUT" in *"requires PREBUILT_MANIFEST"*) check "names the missing manifest" yes yes ;; *) check "names the missing manifest" yes no ;; esac
rm -f "$FAKE_ROOT/manifest"
OUT="$(run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "missing manifest file: exit 2" 2 $RC
case "$OUT" in *"PREBUILT_MANIFEST not found"*) check "names the missing file" yes yes ;; *) check "names the missing file" yes no ;; esac
mk_prebuilt
ln -s "$FAKE_ROOT/artifact" "$FAKE_ROOT/artifact.link"
OUT="$(PREBUILT_BIN="$FAKE_ROOT/artifact.link" run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "symlinked artifact: exit 2" 2 $RC
case "$OUT" in *"symlink"*) check "names the symlink refusal" yes yes ;; *) check "names the symlink refusal" yes no ;; esac
mk_prebuilt
echo 'EVIL=1' >> "$FAKE_ROOT/manifest"
OUT="$(run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "unknown manifest key refused (exit 2)" 2 $RC
case "$OUT" in *"not allowed"*) check "names the unknown key" yes yes ;; *) check "names the unknown key" yes no ;; esac
check "service never stopped on manifest refusals" running "$(cat "$FAKE_ROOT/svc_state")"

echo "== T32: PREBUILT_BIN dry-run verifies without any SSH/transport call =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
mk_prebuilt
SSH_TRANSPORT=gcp_iap GCP_PROJECT=fake-project GCP_ZONE=us-test-1a \
  run_deploy '' "$MERGED_SHA" --dry-run >/dev/null 2>&1
RC=$?
check "dry-run exit code" 0 $RC
check "dry-run made zero gcloud/IAP calls" 0 "$(cat "$FAKE_ROOT/gcloud_calls" 2>/dev/null | wc -l | tr -d ' ')"
check "dry-run invoked no cargo" 0 "$(cat "$FAKE_ROOT/cargo_calls" 2>/dev/null | wc -l | tr -d ' ')"
check "dry-run staged nothing" 0 "$(find "$FAKE_ROOT/staging" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
check "dry-run left the service running" running "$(cat "$FAKE_ROOT/svc_state")"

echo "== T33: PREBUILT_BIN happy path transfers the verified artifact =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
mk_prebuilt
OUT="$(run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 0 $RC
check "live binary is the prebuilt artifact" "$(shasum -a 256 "$FAKE_ROOT/artifact" | awk '{print $1}')" "$(shasum -a 256 "$FAKE_ROOT/opt/snap/snap-log-forwarder" | awk '{print $1}')"
check ".prev kept as OLD" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder.prev")"
check "local build skipped" 0 "$(cat "$FAKE_ROOT/cargo_calls" 2>/dev/null | wc -l | tr -d ' ')"
case "$OUT" in *"local build and tests SKIPPED"*) check "skip disclosed in output" yes yes ;; *) check "skip disclosed in output" yes no ;; esac
case "$(cat "$FAKE_ROOT/deploy.log")" in *"PREBUILT_BIN mode"*"rollback=none"*) check "audit records prebuilt mode + rollback=none" yes yes ;; *) check "audit records prebuilt mode + rollback=none" yes no ;; esac

echo "== T34: PREBUILT_BIN health-check failure rolls back to the previous binary =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
touch "$FAKE_ROOT/health_fail"
mk_prebuilt
OUT="$(run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 1 $RC
check "rolled back to OLD" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check "service running after rollback" running "$(cat "$FAKE_ROOT/svc_state")"
case "$(cat "$FAKE_ROOT/deploy.log")" in *"deploy FAILED stage=install"*"rollback=restored"*) check "audit records rollback=restored" yes yes ;; *) check "audit records rollback=restored" yes no ;; esac

echo "== T36: replacing the original artifact after snapshotting cannot affect the transfer =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
mk_prebuilt
_expected_sum="$(shasum -a 256 "$FAKE_ROOT/artifact" | awk '{print $1}')"
OUT="$(STUB_TAMPER_ORIGINAL=1 run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 0 $RC
check "live binary is the SNAPSHOT content, not the tampered original" "$_expected_sum" "$(shasum -a 256 "$FAKE_ROOT/opt/snap/snap-log-forwarder" | awk '{print $1}')"
check "original artifact was actually tampered mid-run" TAMPERED-AFTER-SNAPSHOT "$(cat "$FAKE_ROOT/artifact")"
check "no false success (audit rollback=none)" 1 "$(grep -c 'deploy OK' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)"

echo "== T35: PREBUILT_BIN ambiguous installer outcome retains staging, audits unknown =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
mk_prebuilt
OUT="$(STUB_CRASH_INSTALL=1 run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 1 $RC
case "$OUT" in *"retaining remote staging"*) check "retention warning emitted" yes yes ;; *) check "retention warning emitted" yes no ;; esac
check "no false success logged" 0 "$(grep -c 'deploy OK' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)"
check "audited rollback=unknown" 1 "$(grep -c 'stage=install.*rollback=unknown' "$FAKE_ROOT/deploy.log" 2>/dev/null || true)"
check "staging retained for inspection" 1 "$(find "$FAKE_ROOT/staging" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
check "live binary untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"

echo "== T37: ELF header type gate rejects objects/libs, accepts executables =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
printf 'OLD' > "$FAKE_ROOT/opt/snap/snap-log-forwarder"; chmod +x "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
# 1) x86-64 relocatable object (ET_REL): header bytes are authoritative even
#    when file(1) would describe it generically.
FIX_ETYPE=1 FIX_FILE_OUT="ELF 64-bit LSB relocatable, x86-64, version 1 (SYSV)" mk_prebuilt
OUT="$(run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "ET_REL .o refused (exit 2)" 2 $RC
case "$OUT" in *"relocatable object"*) check "names the object problem" yes yes ;; *) check "names the object problem" yes no ;; esac
check "nothing transferred for .o" 0 "$(find "$FAKE_ROOT/staging" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
# 2) x86-64 shared library (ET_DYN without PT_INTERP)
FIX_ETYPE=3 FIX_INTERP=0 FIX_FILE_OUT="ELF 64-bit LSB shared object, x86-64, version 1 (SYSV)" mk_prebuilt
OUT="$(run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "ET_DYN shared object refused (exit 2)" 2 $RC
case "$OUT" in *"shared library, not a PIE"*) check "names the shared-object problem" yes yes ;; *) check "names the shared-object problem" yes no ;; esac
check "nothing transferred for .so" 0 "$(find "$FAKE_ROOT/staging" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
# 3) plain ET_EXEC x86-64 executable: accepted
FIX_ETYPE=2 FIX_INTERP=0 FIX_FILE_OUT="ELF 64-bit LSB executable, x86-64, version 1 (SYSV), statically linked" mk_prebuilt
_exp="$(shasum -a 256 "$FAKE_ROOT/artifact" | awk '{print $1}')"
OUT="$(run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "ET_EXEC accepted (exit 0)" 0 $RC
check "ET_EXEC installed live" "$_exp" "$(shasum -a 256 "$FAKE_ROOT/opt/snap/snap-log-forwarder" | awk '{print $1}')"
# 4) x86-64 PIE (ET_DYN + PT_INTERP): accepted
mk_prebuilt
_exp="$(shasum -a 256 "$FAKE_ROOT/artifact" | awk '{print $1}')"
OUT="$(run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "PIE accepted (exit 0)" 0 $RC
check "PIE installed live" "$_exp" "$(shasum -a 256 "$FAKE_ROOT/opt/snap/snap-log-forwarder" | awk '{print $1}')"
# 5) wrong architecture in the header (aarch64=183) with a lying file(1):
#    the header machine field must catch it.
FIX_MACHINE=183 mk_prebuilt
OUT="$(run_deploy '' "$MERGED_SHA" 2>&1)"; RC=$?
check "aarch64 header refused despite file(1) lie (exit 2)" 2 $RC
case "$OUT" in *"not x86-64"*) check "names the machine problem" yes yes ;; *) check "names the machine problem" yes no ;; esac
check "nothing transferred for wrong arch" 0 "$(find "$FAKE_ROOT/staging" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
check "service never stopped across ELF-type cases" running "$(cat "$FAKE_ROOT/svc_state")"

# ===================================================================
# T38-T50: provision.sh — staging EnvironmentFile contract
# Stubbed sudo emulates root-only primitives (ownership intent is recorded
# in the call log; the real root-ownership proof is the VM run recorded in
# openspec tasks). systemctl is stubbed and records every invocation, so
# "zero service start/enable" is asserted directly.
# ===================================================================
echo "provision.sh — staging EnvironmentFile contract"

prov_setup() {
  setup
  cat > "$STUB/sudo" <<'STUBEOF'
#!/bin/bash
echo "sudo $*" >> "${FAKE_ROOT:?}/prov_sudo_calls"
a=(); for x in "$@"; do [ "$x" = "-n" ] || a+=("$x"); done
cmd="${a[0]}"; set -- "${a[@]:1}"
case "$cmd" in
  true) exit 0 ;;
  stat) echo 0; exit 0 ;;
  chown) exit 0 ;;
  install)
    d=0; m=""; paths=()
    while [ $# -gt 0 ]; do
      case "$1" in
        -d) d=1 ;;
        -m) m="$2"; shift ;;
        -o|-g) shift ;;
        *) paths+=("$1") ;;
      esac
      shift
    done
    for p in "${paths[@]}"; do
      if [ "$d" = 1 ]; then mkdir -p "$p"; else mkdir -p "$(dirname "$p")"; : > "$p"; fi
      [ -n "$m" ] && chmod "$m" "$p"
    done
    exit 0 ;;
  systemctl) echo "systemctl $*" >> "${FAKE_ROOT:?}/svc_calls"; exit 0 ;;
  ln)
    # GNU-faithful 'ln -T -- src dest': fails if ANYTHING already exists at
    # the destination (file, symlink, or directory). provision.sh has no
    # plain-ln fallback, so any other ln form is a harness error.
    t=0; args=()
    for x in "$@"; do
      case "$x" in
        -T) t=1 ;;
        --) ;;
        *) args+=("$x") ;;
      esac
    done
    if [ "$t" != 1 ] || [ "${#args[@]}" != 2 ]; then
      echo "stub sudo: only 'ln -T -- src dest' is supported" >&2; exit 1
    fi
    src="${args[0]}"; dest="${args[1]}"
    # PROV_RACE simulates a concurrent creator materializing at the
    # destination while publication is in flight. Scoped to the env
    # file only: the tmpfiles conf publish must not trip the race.
    case "$dest" in
      */etc/default/env)
        case "${PROV_RACE:-}" in
          mkdir) mkdir -p "$dest" ;;
          symlink) ln -s /etc/hosts "$dest" 2>/dev/null || true ;;
          badwinner) printf 'SINK_PROVIDER=other\nGCL_PROJECT_ID=proj-evil-SECRET\n' > "$dest" ;;
        esac
        ;;
    esac
    if [ -e "$dest" ] || [ -L "$dest" ]; then exit 1; fi
    ln -- "$src" "$dest"
    exit $? ;;
  *) exec "$cmd" "$@" ;;
esac
STUBEOF
  chmod +x "$STUB/sudo"
  cat > "$STUB/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "${FAKE_ROOT:?}/svc_calls"
exit 0
EOF
  chmod +x "$STUB/systemctl"
  cat > "$STUB/systemd-tmpfiles" <<'EOF'
#!/bin/sh
echo "systemd-tmpfiles $*" >> "${FAKE_ROOT:?}/tmpfiles_calls"
exit 0
EOF
  chmod +x "$STUB/systemd-tmpfiles"
  PROOT="$FAKE_ROOT/prov"
  mkdir -p "$PROOT/etc/default" "$PROOT/etc/tmpfiles.d" "$FAKE_ROOT/etc/systemd"
}

run_provision() { # [KEY=VAL ...] — passed to env
  env PATH="$STUB:$PATH" \
    INSTALL_DIR="$PROOT/opt" STATE_DIR="$PROOT/var" \
    ENV_FILE="$PROOT/etc/default/env" UNIT="$FAKE_ROOT/etc/systemd/unit.service" \
    LOCK_DIR="$PROOT/lock" TMPFILES_CONF="$PROOT/etc/tmpfiles.d/snap-deploy.conf" SUDO="$STUB/sudo" PROV_RACE="${PROV_RACE:-}" \
    "$@" bash "$DEPLOY_DIR/provision.sh"
}

perms_of() { stat -f '%Lp' "$1" 2>/dev/null || stat -c '%a' "$1" 2>/dev/null; }
svc_violations() { local n; n=$(grep -cE 'systemctl (start|enable)' "$FAKE_ROOT/svc_calls" 2>/dev/null); echo "${n:-0}"; }

# T38 — fresh setup: exact contract, 0600, root-ownership intent, no service calls
prov_setup
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
ENVF="$PROOT/etc/default/env"
check "T38 fresh provision exit 0" 0 $RC
check "T38 env file created" yes "$([ -f "$ENVF" ] && echo yes || echo no)"
check "T38 SINK_PROVIDER" "SINK_PROVIDER=gcp" "$(grep '^SINK_PROVIDER=' "$ENVF")"
check "T38 SOURCE_PATHS" "SOURCE_PATHS=$PROOT/var/incoming/app.jsonl" "$(grep '^SOURCE_PATHS=' "$ENVF")"
check "T38 GCL_PROJECT_ID" "GCL_PROJECT_ID=proj-test-001" "$(grep '^GCL_PROJECT_ID=' "$ENVF")"
check "T38 GCL_LOG_NAME" "GCL_LOG_NAME=snap-log-forwarder-staging" "$(grep '^GCL_LOG_NAME=' "$ENVF")"
check "T38 CHECKPOINT_PATH" "CHECKPOINT_PATH=$PROOT/var/checkpoints.json" "$(grep '^CHECKPOINT_PATH=' "$ENVF")"
check "T38 STARTUP_POLICY" "STARTUP_POLICY=backfill" "$(grep '^STARTUP_POLICY=' "$ENVF")"
check "T38 no legacy keys" 0 "$(grep -cE '^(CLOUD_LOG_API_URL|CLOUD_LOG_API_KEY|WATCH_FILE_PATH|RUST_LOG_JSON_PATH)=' "$ENVF" || true)"
check "T38 mode 0600" 600 "$(perms_of "$ENVF")"
check "T38 root-owned 0600 via privileged mktemp+tee" yes "$(grep -q '^sudo mktemp' "$FAKE_ROOT/prov_sudo_calls" && grep -q '^sudo tee' "$FAKE_ROOT/prov_sudo_calls" && echo yes || echo no)"
check "T38 published via ln -T only (no plain-ln fallback)" yes "$(grep -q '^sudo ln -T' "$FAKE_ROOT/prov_sudo_calls" && ! grep -qE '^sudo ln (--|-f|-s)' "$FAKE_ROOT/prov_sudo_calls" && echo yes || echo no)"
check "T38 validation via privileged snapshot cat" yes "$(grep -qE '^sudo (cat|grep)' "$FAKE_ROOT/prov_sudo_calls" || grep -q 'sudo cat' "$FAKE_ROOT/prov_sudo_calls" && echo yes || echo no)"
check "T38 zero service start/enable" 0 "$(svc_violations)"
check "T38 tmpfiles conf recreates lock dir on boot" "d $PROOT/lock 0755 root root -" "$(cat "$PROOT/etc/tmpfiles.d/snap-deploy.conf")"
check "T38 tmpfiles rule applied via sudo" yes "$(grep -q '^sudo systemd-tmpfiles --create' "$FAKE_ROOT/prov_sudo_calls" && echo yes || echo no)"
check "T38 no temp file left behind" 0 "$(find "$PROOT/etc/default" -name '.snap-env.*' -o -name '*.tmp.*' 2>/dev/null | wc -l | tr -d ' ')"

# T38b — tmpfiles conf is never clobbered: identical rule is adopted,
# conflicting content and symlinks fail closed with the file untouched.
prov_setup
printf 'd %s 0755 root root -\n' "$PROOT/lock" >"$PROOT/etc/tmpfiles.d/snap-deploy.conf"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T38b identical tmpfiles conf exit 0" 0 $RC
check "T38b identical tmpfiles conf content" "d $PROOT/lock 0755 root root -" "$(cat "$PROOT/etc/tmpfiles.d/snap-deploy.conf")"
case "$OUT" in *"already present with the expected rule"*) check "T38b reports adoption" yes yes ;; *) check "T38b reports adoption" yes no ;; esac
prov_setup
printf 'd /somewhere/else 0755 root root -\n' >"$PROOT/etc/tmpfiles.d/snap-deploy.conf"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T38b conflicting tmpfiles conf exits nonzero" 1 $RC
check "T38b conflicting tmpfiles conf preserved" "d /somewhere/else 0755 root root -" "$(cat "$PROOT/etc/tmpfiles.d/snap-deploy.conf")"
prov_setup
ln -s /etc/passwd "$PROOT/etc/tmpfiles.d/snap-deploy.conf"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T38b symlinked tmpfiles conf exits nonzero" 1 $RC
check "T38b symlinked tmpfiles conf untouched" "/etc/passwd" "$(readlink "$PROOT/etc/tmpfiles.d/snap-deploy.conf")"

# T39 — missing/invalid project id: failure with ZERO mutation
prov_setup
OUT="$(run_provision 2>&1)"; RC=$?
check "T39 missing project exits nonzero" 1 $RC
case "$OUT" in *GCL_PROJECT_ID*) check "T39 names GCL_PROJECT_ID" yes yes ;; *) check "T39 names GCL_PROJECT_ID" yes no ;; esac
check "T39 no INSTALL_DIR mutation" no "$([ -d "$PROOT/opt" ] && echo yes || echo no)"
check "T39 no env file mutation" no "$([ -e "$PROOT/etc/default/env" ] && echo yes || echo no)"
check "T39 no lock dir mutation" no "$([ -d "$PROOT/lock" ] && echo yes || echo no)"
check "T39 no unit mutation" no "$([ -e "$FAKE_ROOT/etc/systemd/unit.service" ] && echo yes || echo no)"
OUT="$(run_provision 'GCL_PROJECT_ID=Bad Project!' 2>&1)"; RC=$?
check "T39 malformed project exits nonzero" 1 $RC
case "$OUT" in *"valid GCP project id"*) check "T39 names the validity problem" yes yes ;; *) check "T39 names the validity problem" yes no ;; esac

# T40 — repeat run is idempotent: file untouched, published exactly once
prov_setup
run_provision GCL_PROJECT_ID=proj-test-001 >/dev/null 2>&1
D1="$(shasum -a 256 "$PROOT/etc/default/env" | awk '{print $1}')"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
D2="$(shasum -a 256 "$PROOT/etc/default/env" | awk '{print $1}')"
check "T40 repeat exit 0" 0 $RC
case "$OUT" in *"already present"*) check "T40 reports existing file" yes yes ;; *) check "T40 reports existing file" yes no ;; esac
check "T40 file digest unchanged" "$D1" "$D2"
check "T40 published exactly once (mktemp)" 1 "$(grep -c '^sudo mktemp .*\.snap-env\.' "$FAKE_ROOT/prov_sudo_calls")"
check "T40 repeat never re-creates" 0 "$(grep -c 'created env file' <<< "$OUT")"
check "T40 zero service start/enable on repeat" 0 "$(svc_violations)"

# T41 — existing file: mismatch lists key NAMES only, preserves file, no service calls
prov_setup
ENVF="$PROOT/etc/default/env"
printf 'SINK_PROVIDER=gcp\n' > "$ENVF"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T41 missing settings exit nonzero" 1 $RC
for k in SOURCE_PATHS GCL_PROJECT_ID GCL_LOG_NAME CHECKPOINT_PATH STARTUP_POLICY; do
  case "$OUT" in *"$k"*) check "T41 names missing $k" yes yes ;; *) check "T41 names missing $k" yes no ;; esac
done
check "T41 file preserved on mismatch" "SINK_PROVIDER=gcp" "$(cat "$ENVF")"
check "T41 zero service start/enable on mismatch" 0 "$(svc_violations)"
# legacy key present: reported by name, value never printed, file preserved
printf 'SINK_PROVIDER=gcp\nSOURCE_PATHS=/x\nGCL_PROJECT_ID=p\nGCL_LOG_NAME=l\nCHECKPOINT_PATH=/c\nSTARTUP_POLICY=backfill\nCLOUD_LOG_API_URL=https://legacy.example/SECRET-VALUE-XYZ\n' > "$ENVF"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T41 legacy key exits nonzero" 1 $RC
case "$OUT" in *CLOUD_LOG_API_URL*) check "T41 names legacy key" yes yes ;; *) check "T41 names legacy key" yes no ;; esac
case "$OUT" in *SECRET-VALUE-XYZ*) check "T41 never prints values" no yes ;; *) check "T41 never prints values" yes yes ;; esac
check "T41 legacy file preserved" yes "$([ -f "$ENVF" ] && echo yes || echo no)"
check "T41 zero service calls on legacy mismatch" 0 "$(svc_violations)"
# duplicate/conflicting assignment: two SINK_PROVIDER lines are rejected
printf 'SINK_PROVIDER=gcp\nSINK_PROVIDER=other\nSOURCE_PATHS=/x\nGCL_PROJECT_ID=proj-test-001\nGCL_LOG_NAME=l\nCHECKPOINT_PATH=/c\nSTARTUP_POLICY=backfill\n' > "$ENVF"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T41 duplicate setting exits nonzero" 1 $RC
case "$OUT" in *SINK_PROVIDER*) check "T41 names duplicate key" yes yes ;; *) check "T41 names duplicate key" yes no ;; esac
case "$OUT" in *duplicate*) check "T41 flags duplicate class" yes yes ;; *) check "T41 flags duplicate class" yes no ;; esac
check "T41 duplicate file preserved" 2 "$(grep -c '^SINK_PROVIDER=' "$ENVF")"
# project differing from the requested one: rejected by key name, value never printed
printf 'SINK_PROVIDER=gcp\nSOURCE_PATHS=/x\nGCL_PROJECT_ID=PROJ-OLD-SECRET-XYZ\nGCL_LOG_NAME=l\nCHECKPOINT_PATH=/c\nSTARTUP_POLICY=backfill\n' > "$ENVF"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T41 project mismatch exits nonzero" 1 $RC
case "$OUT" in *GCL_PROJECT_ID*) check "T41 names mismatched key" yes yes ;; *) check "T41 names mismatched key" yes no ;; esac
case "$OUT" in *PROJ-OLD-SECRET-XYZ*) check "T41 never prints old project value" no yes ;; *) check "T41 never prints old project value" yes yes ;; esac
check "T41 mismatch file preserved" yes "$([ -f "$ENVF" ] && echo yes || echo no)"
check "T41 zero service calls on mismatch paths" 0 "$(svc_violations)"

# T42 — two concurrent creators on an empty destination: the no-clobber ln
# primitive guarantees exactly one CREATOR; the loser re-reads, validates the
# winner's conforming file, and ADOPTS it (exits 0) — nothing is clobbered.
prov_setup
ENVF="$PROOT/etc/default/env"
run_provision GCL_PROJECT_ID=proj-test-001 >"$FAKE_ROOT/c1.out" 2>&1 & P1=$!
run_provision GCL_PROJECT_ID=proj-test-001 >"$FAKE_ROOT/c2.out" 2>&1 & P2=$!
wait "$P1"; R1=$?; wait "$P2"; R2=$?
ALL_OUT="$(cat "$FAKE_ROOT/c1.out")$(cat "$FAKE_ROOT/c2.out")"
check "T42 both racers exit 0 (loser adopts winner)" "0 0" "$R1 $R2"
check "T42 exactly one creator" 1 "$(grep -c 'created env file' <<< "$ALL_OUT")"
check "T42 adopted-or-present message present" yes "$(grep -q 'adopted\|already present' <<< "$ALL_OUT" && echo yes || echo no)"
check "T42 published file is the contract" "SINK_PROVIDER=gcp" "$(grep '^SINK_PROVIDER=' "$ENVF")"
check "T42 project is the requested one" "GCL_PROJECT_ID=proj-test-001" "$(grep '^GCL_PROJECT_ID=' "$ENVF")"
check "T42 no temp files left by racers" 0 "$(find "$PROOT/etc/default" \( -name '.snap-env.*' -o -name '*.tmp.*' \) 2>/dev/null | wc -l | tr -d ' ')"
check "T42 zero service start/enable" 0 "$(svc_violations)"

# T43 — read failure, symlink/directory destinations, unknown keys.
# (Root-owned destination semantics: the harness sudo stub runs as the test
# user, so an unreadable file is simulated via mode 000 — the privileged-read
# failure path is identical; true root ownership is VM-verified, tasks 1.5.)
prov_setup
ENVF="$PROOT/etc/default/env"
printf 'SINK_PROVIDER=gcp\nSOURCE_PATHS=/x\nGCL_PROJECT_ID=proj-test-001\nGCL_LOG_NAME=l\nCHECKPOINT_PATH=/c\nSTARTUP_POLICY=backfill\n' > "$ENVF"
chmod 000 "$ENVF"
P_BEFORE="$(perms_of "$ENVF")"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T43 unreadable env exits nonzero" 1 $RC
case "$OUT" in *"cannot read"*) check "T43 names the read failure" yes yes ;; *) check "T43 names the read failure" yes no ;; esac
check "T43 unreadable file untouched (mode preserved)" "$P_BEFORE" "$(perms_of "$ENVF")"
check "T43 read failure mutates no dirs" no "$([ -d "$PROOT/opt" ] && echo yes || echo no)"
chmod 644 "$ENVF"
# symlink destination refused before any mutation
rm "$ENVF"; ln -s /etc/hosts "$ENVF"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T43 symlink destination refused" 1 $RC
case "$OUT" in *symlink*) check "T43 names symlink refusal" yes yes ;; *) check "T43 names symlink refusal" yes no ;; esac
check "T43 symlink target untouched" yes "$([ -e /etc/hosts ] && echo yes || echo no)"
rm "$ENVF"; mkdir "$ENVF"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T43 directory destination refused" 1 $RC
case "$OUT" in *directory*) check "T43 names directory refusal" yes yes ;; *) check "T43 names directory refusal" yes no ;; esac
rmdir "$ENVF"
# unknown key rejected by name; value never printed
printf 'SINK_PROVIDER=gcp\nSOURCE_PATHS=/x\nGCL_PROJECT_ID=proj-test-001\nGCL_LOG_NAME=l\nCHECKPOINT_PATH=/c\nSTARTUP_POLICY=backfill\nMYSTERY_KEY=top-secret-value\n' > "$ENVF"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T43 unknown key exits nonzero" 1 $RC
case "$OUT" in *MYSTERY_KEY*) check "T43 names unknown key" yes yes ;; *) check "T43 names unknown key" yes no ;; esac
case "$OUT" in *top-secret-value*) check "T43 never prints unknown value" no yes ;; *) check "T43 never prints unknown value" yes yes ;; esac
check "T43 unknown-key file preserved" yes "$([ -f "$ENVF" ] && echo yes || echo no)"
check "T43 zero service calls across T43" 0 "$(svc_violations)"

# T44-T46 — publication races: PROV_RACE makes the stubbed 'ln -T' see a
# concurrent creator materialize at the destination first. The loser must
# refuse (or adopt only a conforming regular nonsymlink file), never follow a
# symlink, never write inside a directory, never clobber, and never start the
# service.
prov_setup
ENVF="$PROOT/etc/default/env"
PROV_RACE=mkdir OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T44 directory-at-publish exits nonzero" 1 $RC
case "$OUT" in *"now a directory"*) check "T44 names the directory race" yes yes ;; *) check "T44 names the directory race" yes no ;; esac
check "T44 destination directory preserved" yes "$([ -d "$ENVF" ] && echo yes || echo no)"
check "T44 nothing written inside the directory" 0 "$(find "$ENVF" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
check "T44 no temp files left" 0 "$(find "$PROOT/etc/default" -name '.snap-env.*' 2>/dev/null | wc -l | tr -d ' ')"
check "T44 zero service start/enable" 0 "$(svc_violations)"

prov_setup
ENVF="$PROOT/etc/default/env"
PROV_RACE=symlink OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T45 symlink-at-publish exits nonzero" 1 $RC
case "$OUT" in *"now a symlink"*) check "T45 names the symlink race" yes yes ;; *) check "T45 names the symlink race" yes no ;; esac
check "T45 symlink preserved (never followed)" yes "$([ -L "$ENVF" ] && [ "$(readlink "$ENVF")" = /etc/hosts ] && echo yes || echo no)"
check "T45 symlink target untouched" yes "$([ -e /etc/hosts ] && echo yes || echo no)"
check "T45 no temp files left" 0 "$(find "$PROOT/etc/default" -name '.snap-env.*' 2>/dev/null | wc -l | tr -d ' ')"
check "T45 zero service start/enable" 0 "$(svc_violations)"
rm -f "$ENVF"

prov_setup
ENVF="$PROOT/etc/default/env"
PROV_RACE=badwinner OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T46 invalid concurrent winner exits nonzero" 1 $RC
case "$OUT" in *invalid*) check "T46 names the invalid winner" yes yes ;; *) check "T46 names the invalid winner" yes no ;; esac
check "T46 winner file preserved (not clobbered)" "SINK_PROVIDER=other" "$(grep '^SINK_PROVIDER=' "$ENVF")"
check "T46 winner's evil value never printed" 0 "$(grep -c 'proj-evil-SECRET' <<< "$OUT" || true)"
check "T46 no adoption message" 0 "$(grep -c 'adopted' <<< "$OUT" || true)"
check "T46 no temp files left" 0 "$(find "$PROOT/etc/default" -name '.snap-env.*' 2>/dev/null | wc -l | tr -d ' ')"
check "T46 zero service start/enable" 0 "$(svc_violations)"

# T47 — strict canonical subset: indented and whitespace-variant assignments
# are malformed data errors (rejected by line number, content never printed);
# file and services untouched. Duplicate keys stay rejected (T41).
prov_setup
ENVF="$PROOT/etc/default/env"
printf 'SINK_PROVIDER=gcp\nSOURCE_PATHS=/x\nGCL_PROJECT_ID=proj-test-001\nGCL_LOG_NAME=l\nCHECKPOINT_PATH=/c\nSTARTUP_POLICY=backfill\n  GCL_PROJECT_ID=proj-old-INDENT-SECRET\nGCL_LOG_NAME = l-with-space-SECRET\n' > "$ENVF"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T47 indented/whitespace variants exit nonzero" 1 $RC
case "$OUT" in *non-canonical*) check "T47 flags the non-canonical class" yes yes ;; *) check "T47 flags the non-canonical class" yes no ;; esac
case "$OUT" in *line7*line8*) check "T47 names the offending line numbers" yes yes ;; *) check "T47 names the offending line numbers" yes no ;; esac
case "$OUT" in *INDENT-SECRET*|*l-with-space-SECRET*) check "T47 never prints offending line content" no yes ;; *) check "T47 never prints offending line content" yes yes ;; esac
check "T47 file preserved" 2 "$(grep -c 'SECRET' "$ENVF" || true)"
check "T47 zero service start/enable" 0 "$(svc_violations)"
check "T47 no INSTALL_DIR mutation on validation failure" no "$([ -d "$PROOT/opt" ] && echo yes || echo no)"

# T48 — dangling unit symlink refused in preflight: the target is never
# created (a truly dangling link — the case where `[ ! -f "$UNIT" ]` would
# follow it and `tee` would write through it), no directories are mutated,
# and no service is started. (The unit check runs in section 0b, before
# toolchain/lock/install/state changes.)
prov_setup
UNITF="$FAKE_ROOT/etc/systemd/unit.service"
UNIT_TARGET="$FAKE_ROOT/unit-target" # intentionally never created
ln -s "$UNIT_TARGET" "$UNITF"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T48 dangling unit symlink exits nonzero" 1 $RC
case "$OUT" in *unit*symlink*) check "T48 names the unit symlink refusal" yes yes ;; *) check "T48 names the unit symlink refusal" yes no ;; esac
check "T48 dangling unit symlink preserved" yes "$([ -L "$UNITF" ] && [ "$(readlink "$UNITF")" = "$UNIT_TARGET" ] && echo yes || echo no)"
check "T48 dangling target still absent (never written through)" no "$([ -e "$UNIT_TARGET" ] && echo yes || echo no)"
check "T48 no INSTALL_DIR mutation on unit-symlink refusal" no "$([ -d "$PROOT/opt" ] && echo yes || echo no)"
check "T48 no STATE_DIR mutation on unit-symlink refusal" no "$([ -d "$PROOT/var" ] && echo yes || echo no)"
check "T48 no LOCK_DIR mutation on unit-symlink refusal" no "$([ -d "$PROOT/lock" ] && echo yes || echo no)"
check "T48 zero service start/enable" 0 "$(svc_violations)"

# T49 — missing EnvironmentFile parent directory fails in preflight with
# zero mutation (no toolchain/lock/install/state/unit changes). ENV_FILE is
# overridden via run_provision's env arguments (last assignment wins).
prov_setup
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 ENV_FILE="$PROOT/missing/env" 2>&1)"; RC=$?
check "T49 missing parent directory exits nonzero" 1 $RC
case "$OUT" in *"destination directory"*) check "T49 names the missing parent" yes yes ;; *) check "T49 names the missing parent" yes no ;; esac
check "T49 no INSTALL_DIR mutation on missing parent" no "$([ -d "$PROOT/opt" ] && echo yes || echo no)"
check "T49 no STATE_DIR mutation on missing parent" no "$([ -d "$PROOT/var" ] && echo yes || echo no)"
check "T49 no LOCK_DIR mutation on missing parent" no "$([ -d "$PROOT/lock" ] && echo yes || echo no)"
check "T49 no unit created on missing parent" no "$([ -e "$FAKE_ROOT/etc/systemd/unit.service" ] && echo yes || echo no)"
check "T49 zero service start/enable" 0 "$(svc_violations)"

# T50 — operator-editable contract: an existing conforming file whose
# SOURCE_PATHS/GCL_LOG_NAME/CHECKPOINT_PATH/STARTUP_POLICY differ from the
# provisioned defaults is accepted and left untouched (only SINK_PROVIDER
# and GCL_PROJECT_ID are pinned).
prov_setup
ENVF="$PROOT/etc/default/env"
printf 'SINK_PROVIDER=gcp\nSOURCE_PATHS=/operator/custom.jsonl\nGCL_PROJECT_ID=proj-test-001\nGCL_LOG_NAME=operator-log\nCHECKPOINT_PATH=/operator/ckpt.json\nSTARTUP_POLICY=latest\n' > "$ENVF"
BEFORE="$(shasum -a 256 "$ENVF" | awk '{print $1}')"
OUT="$(run_provision GCL_PROJECT_ID=proj-test-001 2>&1)"; RC=$?
check "T50 operator-edited values accepted" 0 $RC
check "T50 operator-edited file untouched" "$BEFORE" "$(shasum -a 256 "$ENVF" | awk '{print $1}')"
check "T50 zero service start/enable" 0 "$(svc_violations)"

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
