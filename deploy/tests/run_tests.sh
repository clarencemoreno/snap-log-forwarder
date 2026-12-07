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

  cat > "$STUB/cargo" <<'EOF'
#!/bin/sh
case "$1" in
  test) exit 0 ;;
  build) mkdir -p target/release; printf '%s' "${STUB_BIN_CONTENT:-NEWBIN}" > target/release/snap-log-forwarder ;;
esac
EOF
  cat > "$STUB/ssh" <<'EOF'
#!/bin/sh
shift
exec bash -c "$*"
EOF
  cat > "$STUB/scp" <<'EOF'
#!/bin/sh
SRC=""; DST=""
for a in "$@"; do
  case "$a" in -*) continue ;; esac
  if [ -z "$SRC" ]; then SRC="$a"; else DST="$a"; fi
done
case "$DST" in *:*) REMOTE="${DST#*:}" ;; *) REMOTE="$DST" ;; esac
mkdir -p "$(dirname "$REMOTE")"
cp "$SRC" "$REMOTE"
EOF
  cat > "$STUB/systemctl" <<'EOF'
#!/bin/sh
STATE="$FAKE_ROOT/svc_state"
case "$1" in
  is-active) [ "$(cat "$STATE" 2>/dev/null)" = running ] && exit 0 || exit 3 ;;
  stop) echo stopped > "$STATE" ;;
  start|restart)
    if [ -f "$FAKE_ROOT/health_fail" ]; then echo stopped > "$STATE"; else echo running > "$STATE"; fi ;;
esac
exit 0
EOF
  cat > "$STUB/sha256sum" <<'EOF'
#!/bin/sh
exec shasum -a 256 "$@"
EOF
  chmod +x "$STUB"/*
  export PATH="$STUB:$PATH"

  git init -q --bare "$FAKE_ROOT/origin.git"
  git clone -q "$FAKE_ROOT/origin.git" "$FAKE_ROOT/work" 2>/dev/null
  cd "$FAKE_ROOT/work"
  git config user.email t@t; git config user.name t
  echo init > f; git add f; git commit -qm init; git branch -M main -q
  git push -q origin main
  MERGED_SHA="$(git rev-parse HEAD)"
  git checkout -q -b feat
  echo unmerged > g; git add g; git commit -qm unmerged
  UNMERGED_SHA="$(git rev-parse HEAD)"
  git checkout -q main
}

run_deploy() { # run_deploy <sha> — env defaults for the fake runtime VM
  TRADER_HOST=fake REPO_DIR="$FAKE_ROOT/work" \
  INSTALL_DIR="$FAKE_ROOT/opt/snap" SERVICE_NAME=svc \
  BINARY_NAME=snap-log-forwarder DRAIN_TIMEOUT_SECS=1 HEALTH_CHECK_SECS=1 \
  DEPLOY_LOG="$FAKE_ROOT/deploy.log" STUB_BIN_CONTENT="${1:-NEWBIN}" \
  bash "$DEPLOY_DIR/deploy.sh" "$2"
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
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
printf 'BAD' > "$FAKE_ROOT/opt/snap/staging/snap-log-forwarder.new"
printf '0000000000000000000000000000000000000000000000000000000000000000  snap-log-forwarder.new\n' > "$FAKE_ROOT/opt/snap/staging/snap-log-forwarder.new.sha256"
OUT="$(INSTALL_DIR="$FAKE_ROOT/opt/snap" SERVICE_NAME=svc BINARY_NAME=snap-log-forwarder STAGING_DIR="$FAKE_ROOT/opt/snap/staging" bash "$DEPLOY_DIR/install.sh" abc123 2>&1)"; RC=$?
check "exit code" 1 $RC
case "$OUT" in *"checksum mismatch"*) check "mismatch message" yes yes ;; *) check "mismatch message" yes no ;; esac
check "service still running" running "$(cat "$FAKE_ROOT/svc_state")"
check "live binary untouched" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"

echo "== T3: health-check failure rolls back to previous binary =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
touch "$FAKE_ROOT/health_fail"
OUT="$(run_deploy NEWBIN2 "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 1 $RC
check "rolled back to OLD" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
case "$(cat "$FAKE_ROOT/deploy.log")" in *"deploy FAILED"*) check "deploy.log records failure" yes yes ;; *) check "deploy.log records failure" yes no ;; esac

echo "== T4: happy path installs, keeps .prev, logs audit entry =="
setup
mkdir -p "$FAKE_ROOT/opt/snap"
echo OLD > "$FAKE_ROOT/opt/snap/snap-log-forwarder"
echo running > "$FAKE_ROOT/svc_state"
OUT="$(run_deploy NEWBIN "$MERGED_SHA" 2>&1)"; RC=$?
check "exit code" 0 $RC
check "live binary is NEWBIN" NEWBIN "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder")"
check ".prev kept as OLD" OLD "$(cat "$FAKE_ROOT/opt/snap/snap-log-forwarder.prev")"
case "$(cat "$FAKE_ROOT/deploy.log")" in *"deploy OK sha="*) check "deploy.log audit entry" yes yes ;; *) check "deploy.log audit entry" yes no ;; esac
check "service running" running "$(cat "$FAKE_ROOT/svc_state")"

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
