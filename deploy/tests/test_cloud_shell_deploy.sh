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
printf 'gcloud %s\n' "$*" >>"$TEST_ROOT/events"
case "$*" in
  "auth list "*) echo operator@example.com ;;
  "config get-value project") echo portfolio-manager-485109 ;;
  "compute instances describe "*) echo "${FAKE_VM_STATUS:-RUNNING}" ;;
  "compute instances set-scheduling "*) exit 0 ;;
  "compute instances start "*) [ "${FAKE_START_FAIL:-0}" = 0 ] ;;
  "compute instances stop "*) exit 0 ;;
  "compute scp "*) exit 0 ;;
  "storage cp "*) exit 0 ;;
  "logging read "*) echo "2026-12-22T00:00:00Z" ;;
  "compute ssh "*)
    case "$*" in
      *systemd-run*) exit 0 ;;
      *"mktemp -d "*) echo /tmp/snap-deploy-staging/run.fake ;;
      *"bash "*"/install.sh"*) echo "INSTALL_RESULT rollback=none" ;;
      *"MainPID"*) printf 'active|123|%s|100:200\n' "$(sha256sum /bin/true | awk '{print $1}')" ;;
      *"cat > "*|*"rm -rf "*) exit 0 ;;
      *) echo 'active|/opt/snap-staging/snap-log-forwarder|2|35sec' ;;
    esac
    ;;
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
printf '#!/usr/bin/env bash\necho rustc-test\n' >"$STUB/rustc"
chmod +x "$STUB/gcloud" "$STUB/cargo" "$STUB/rustc"

PATH="$STUB:$PATH" \
TEST_ROOT="$TEST_ROOT" \
SNAP_DEPLOY_EVIDENCE_BUCKET="" \
make -C "$REPO_DIR" -s deploy-cloud-shell \
  SHA="$FULL_SHA" ENVIRONMENT=staging DRY_RUN_ONLY=1 \
  >"$TEST_ROOT/dry-run.out" 2>&1 || { cat "$TEST_ROOT/dry-run.out"; exit 1; }

grep -Fq "dry-run-only completed; runtime VM was not changed" \
  "$TEST_ROOT/dry-run.out"
grep -Fq "dry-run: would transfer" "$TEST_ROOT/dry-run.out"
grep -Eq '^compute ssh ' "$TEST_ROOT/gcloud-calls"
! grep -Eq "systemd-run|compute instances (start|stop|set-scheduling)" "$TEST_ROOT/gcloud-calls"
! grep -Eq '^compute scp ' "$TEST_ROOT/gcloud-calls"
PASS=$((PASS + 1))
echo "ok dry-run performs build validation and only read-only IAP preflight"
: >"$TEST_ROOT/gcloud-calls"
check_failure "read-only dry run requires an already-running" \
  "stopped VM dry-run refuses without mutating" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" FAKE_VM_STATUS=TERMINATED \
  SNAP_DEPLOY_EVIDENCE_BUCKET="" "$SCRIPT" --sha "$FULL_SHA" --environment staging --dry-run-only
! grep -Eq "systemd-run|compute instances (start|stop|set-scheduling)" "$TEST_ROOT/gcloud-calls"

: >"$TEST_ROOT/gcloud-calls"
check_failure "live staging requires COMPILER_VM_RESERVATION_HELPER" \
  "missing shared guard fails closed" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  COMPILER_VM_RESERVATION_HELPER="" "$SCRIPT" --sha "$FULL_SHA" --environment staging
! grep -Eq "systemd-run|compute instances (start|stop|set-scheduling)" "$TEST_ROOT/gcloud-calls"

cat >"$TEST_ROOT/fake_guard.py" <<'PYGUARD'
import os, sys
with open(os.path.join(os.environ["TEST_ROOT"], "guard-calls"), "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
with open(os.path.join(os.environ["TEST_ROOT"], "events"), "a") as f:
    f.write("guard " + " ".join(sys.argv[1:]) + "\n")
if sys.argv[1] == "acquire":
    if os.environ.get("FAKE_LOCK_CONFLICT") == "1":
        sys.exit(1)
    print("a" * 32, "12345")
PYGUARD
: >"$TEST_ROOT/gcloud-calls"
check_failure "compiler VM reservation unavailable" \
  "conflicting reservation fails without VM mutation" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" FAKE_LOCK_CONFLICT=1 \
  "$SCRIPT" --sha "$FULL_SHA" --environment staging
! grep -Eq "systemd-run|compute instances (start|stop|set-scheduling)" "$TEST_ROOT/gcloud-calls"

: >"$TEST_ROOT/gcloud-calls"
check_failure "refusing to take over a running staging VM" \
  "running VM refused even after guard acquisition" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" \
  "$SCRIPT" --sha "$FULL_SHA" --environment staging
! grep -Eq "systemd-run|compute instances (start|stop|set-scheduling)" "$TEST_ROOT/gcloud-calls"
! grep -q "^release " "$TEST_ROOT/guard-calls"
: >"$TEST_ROOT/gcloud-calls"
: >"$TEST_ROOT/guard-calls"
check_failure "failed to start staging VM" \
  "uncertain start attempts owned shutdown and retains reservation" \
  env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket \
  COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" FAKE_VM_STATUS=TERMINATED FAKE_START_FAIL=1 \
  "$SCRIPT" --sha "$FULL_SHA" --environment staging
grep -Eq '^compute instances start ' "$TEST_ROOT/gcloud-calls"
grep -Eq '^compute instances stop ' "$TEST_ROOT/gcloud-calls"
grep -q '^verify ' "$TEST_ROOT/guard-calls"
! grep -q '^release ' "$TEST_ROOT/guard-calls"

: >"$TEST_ROOT/events"
printf 'DEPLOY\n' | env PATH="$STUB:$PATH" TEST_ROOT="$TEST_ROOT" \
  SNAP_DEPLOY_EVIDENCE_BUCKET=stub-bucket COMPILER_VM_RESERVATION_HELPER="$TEST_ROOT/fake_guard.py" \
  FAKE_VM_STATUS=TERMINATED "$SCRIPT" --sha "$FULL_SHA" --environment staging \
  >"$TEST_ROOT/live.out" 2>&1 || { cat "$TEST_ROOT/live.out"; exit 1; }
python3 - "$TEST_ROOT/events" <<'PYORDER'
import sys
from pathlib import Path
lines = Path(sys.argv[1]).read_text().splitlines()
idx = lambda prefix: next(i for i, line in enumerate(lines) if line.startswith(prefix))
assert idx("guard acquire") < idx("gcloud compute instances set-scheduling")
assert idx("gcloud compute instances start") < idx("gcloud compute instances stop") < idx("guard release")
PYORDER
PASS=$((PASS + 1))
echo "ok successful mocked staging acquires before scheduling and stops before release"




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
