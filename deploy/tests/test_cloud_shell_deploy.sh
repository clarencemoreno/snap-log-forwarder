#!/usr/bin/env bash
# Focused tests for the Cloud Shell orchestration wrapper.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$HERE/../.." && pwd)"
SCRIPT="$REPO_DIR/deploy/cloud-shell-deploy.sh"
PASS=0

check_failure() {
  local expected="$1" message="$2"
  shift 2
  if "$@" >"$TEST_ROOT/out" 2>&1; then
    echo "FAIL $message: command unexpectedly succeeded" >&2
    exit 1
  fi
  grep -Fq -- "$expected" "$TEST_ROOT/out" \
    || {
      echo "FAIL $message: expected '$expected'" >&2
      cat "$TEST_ROOT/out" >&2
      exit 1
    }
  PASS=$((PASS + 1))
  echo "ok $message"
}

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT
FULL_SHA="$(git -C "$REPO_DIR" rev-parse origin/main)"

check_failure "--environment is required" \
  "missing environment fails" \
  "$SCRIPT" --sha "$FULL_SHA"
check_failure "--sha must be a full 40-character" \
  "short SHA fails" \
  "$SCRIPT" --sha abc --environment staging --dry-run-only
check_failure "production requires --confirm-production" \
  "production confirmation gate fails closed" \
  "$SCRIPT" --sha "$FULL_SHA" --environment production --dry-run-only
check_failure "SNAP_DEPLOY_EVIDENCE_BUCKET is required" \
  "live deployment requires durable evidence" \
  env SNAP_DEPLOY_EVIDENCE_BUCKET="" "$SCRIPT" --sha "$FULL_SHA" --environment staging

STUB="$TEST_ROOT/bin"
mkdir -p "$STUB"
cat >"$STUB/gcloud" <<'EOF'
#!/usr/bin/env bash
set -e
printf '%s\n' "$*" >> "$TEST_ROOT/gcloud-calls"
case "$*" in
  "auth list "*) echo operator@example.com ;;
  "config get-value project") echo portfolio-manager-485109 ;;
  "compute instances describe "*) echo 'RUNNING' ;;
  "compute instances set-scheduling "*) exit 0 ;;
  "compute instances start "*) exit 0 ;;
  "compute instances stop "*) exit 0 ;;
  "compute ssh "*) echo 'active|/opt/snap-staging/snap-log-forwarder|2|35sec' ;;
  *) exit 1 ;;
esac
EOF
cat >"$STUB/cargo" <<'EOF'
#!/usr/bin/env bash
set -e
printf '%s\n' "$*" >> "$TEST_ROOT/cargo-calls"
case "$1" in
  test) exit 0 ;;
  build)
    mkdir -p target/release
    cp /bin/true target/release/snap-log-forwarder
    ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$STUB/gcloud" "$STUB/cargo"

PATH="$STUB:$PATH" \
TEST_ROOT="$TEST_ROOT" \
SNAP_DEPLOY_EVIDENCE_BUCKET="" \
make -C "$REPO_DIR" -s deploy-cloud-shell \
  SHA="$FULL_SHA" ENVIRONMENT=staging DRY_RUN_ONLY=1 \
  >"$TEST_ROOT/dry-run.out" 2>&1

grep -Fq "dry-run-only completed; runtime VM was not changed" \
  "$TEST_ROOT/dry-run.out"
grep -Fq "dry-run: would transfer" "$TEST_ROOT/dry-run.out"
grep -Eq '^compute ssh ' "$TEST_ROOT/gcloud-calls"
grep -Fq "systemd-run" "$TEST_ROOT/gcloud-calls"
! grep -Eq '^compute scp ' "$TEST_ROOT/gcloud-calls"
PASS=$((PASS + 1))
echo "ok dry-run performs build validation and only read-only IAP preflight"

grep -Fq "deploy-cloud-shell-staging-main:" "$REPO_DIR/Makefile"
grep -Fq 'git rev-parse origin/main' "$REPO_DIR/Makefile"
grep -Fq -- '--environment staging' "$REPO_DIR/Makefile"
PASS=$((PASS + 1))
echo "ok staging-main convenience target uses origin/main"

grep -Fq "deploy-cloud-shell-production-main:" "$REPO_DIR/Makefile"
grep -Fq -- '--environment production --confirm-production' "$REPO_DIR/Makefile"
PASS=$((PASS + 1))
echo "ok production-main convenience target preserves confirmation"

grep -Fq -- '--clear-termination-time' "$SCRIPT"
grep -Fq -- '--clear-max-run-duration' "$SCRIPT"
PASS=$((PASS + 1))
echo "ok stopped staging VM clears stale termination schedules"

grep -Fq 'SNAP_DEPLOY_EVIDENCE_BUCKET ?= titan-project-10122026-snap-deploy-evidence' "$REPO_DIR/Makefile"
PASS=$((PASS + 1))
echo "ok evidence bucket default is configured"

grep -Fq 'GCP_PROJECT ?= portfolio-manager-485109' "$REPO_DIR/Makefile"
grep -Fq 'GCP_ZONE ?= us-central1-a' "$REPO_DIR/Makefile"
grep -Fq 'STAGING_INSTANCE ?= titan-compiler-vm' "$REPO_DIR/Makefile"
grep -Fq 'PRODUCTION_INSTANCE ?= portfolio-manager-rust' "$REPO_DIR/Makefile"
PASS=$((PASS + 1))
echo "ok GCP deployment defaults are configured"

echo "cloud-shell-deploy tests: $PASS passed, 0 failed"
