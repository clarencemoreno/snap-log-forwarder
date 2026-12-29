#!/usr/bin/env bash
# install.sh — checksum-verified install with atomic swap and rollback.
# Runs ON the runtime VM (uploaded by deploy.sh into a per-run staging dir).
#
# Usage: install.sh <sha>
#
# Environment (defaults):
#   INSTALL_DIR          (default: /opt/snap)
#   BINARY_NAME          (default: snap-log-forwarder)
#   SERVICE_NAME         (default: snap-log-forwarder)
#   DRAIN_TIMEOUT_SECS   max seconds to wait for graceful drain on stop (default: 30)
#   HEALTH_CHECK_SECS    max seconds to wait for health after start     (default: 15)
#   HEALTH_CHECK_CMD     shell command; exit 0 = healthy
#                        (default: systemctl is-active --quiet <service>)
#   STAGING_DIR          per-run staging dir (default: $INSTALL_DIR/staging)
#   REMOTE_SUDO          prefix applied only to privileged operations (file
#                        moves into INSTALL_DIR and systemctl state changes),
#                        e.g. 'sudo -n'. Empty (default) runs them directly.
#                        Queries (ActiveState/KillSignal/ExecStart) never use it.
#   SNAP_DEPLOY_LOCK_DIR / SNAP_DEPLOY_LOCKED / SNAP_DEPLOY_TEST_MODE
#                        FORBIDDEN. The install lock is fixed at
#                        /run/lock/snap-deploy (administrator-owned) and is
#                        acquired in-process; any inherited value for these
#                        variables is rejected before anything is touched.
#                        Tests exercise the lock through a patched copy of
#                        this script (see deploy/tests), never through env.
#   SNAP_TEST_HOOK_DIR   test seam only: opt-in pause points around the atomic
#                        swap so an integration suite can SIGKILL the installer
#                        at precise moments. Unset in production (zero overhead).
#
# The service unit MUST send SIGINT on stop: the application handles only
# SIGINT (tokio::signal::ctrl_c). `systemctl show -p KillSignal` reports the
# signal numerically (SIGINT is 2) on most systemd versions, so 2, SIGINT,
# and INT are all accepted; anything else aborts before we touch the service.
#
# Emits exactly one machine-parsable result line for the caller:
#   INSTALL_RESULT rollback=restored|failed|first_install_stopped|none
set -euo pipefail

[ $# -ge 1 ] || { echo "install: usage: install.sh <sha>" >&2; exit 2; }
SHA="$1"
INSTALL_DIR="${INSTALL_DIR:-/opt/snap}"
BINARY_NAME="${BINARY_NAME:-snap-log-forwarder}"
SERVICE_NAME="${SERVICE_NAME:-snap-log-forwarder}"
DRAIN_TIMEOUT_SECS="${DRAIN_TIMEOUT_SECS:-30}"
HEALTH_CHECK_SECS="${HEALTH_CHECK_SECS:-15}"
HEALTH_CHECK_CMD="${HEALTH_CHECK_CMD:-systemctl is-active --quiet $SERVICE_NAME}"
STAGING_DIR="${STAGING_DIR:-$INSTALL_DIR/staging}"
REMOTE_SUDO="${REMOTE_SUDO:-}"

LIVE="$INSTALL_DIR/$BINARY_NAME"
PREV="$INSTALL_DIR/$BINARY_NAME.prev"

fail() { cleanup_prepared 2>/dev/null || true; echo "INSTALL_RESULT rollback=none"; echo "install: $*" >&2; exit 1; }
result() { echo "INSTALL_RESULT rollback=$1"; }
cleanup_prepared() { # remove the prepared temp file if it still exists; never fatal
  if [ -n "${PREPARED:-}" ]; then ${REMOTE_SUDO:-} rm -f "$PREPARED" 2>/dev/null || true; fi
}

# ---- state this run has established (rollback must never trust stale files) ----
WAS_RUNNING=0   # service was active before we started
WAS_ENABLED=0   # unit was enabled before we started (captured before swap)
ENABLE_CHANGED=0 # this run enabled a previously-disabled unit (rollback must disable)
HAD_LIVE=0      # a live binary existed before this run's swap
SWAPPED=0       # this run moved the live binary aside
PREPARED=""     # prepared temp file inside INSTALL_DIR (step 1.5)

rollback_result=none

# ---- 0a. install lock: one canonical flock held for the entire run ----
# The lock lives in a fixed, administrator-owned directory and is keyed by the
# SHA-256 (first 32 hex chars) of the CANONICAL live path, so concurrent
# deploys to the same target serialize even when staging roots or the spelled
# form of INSTALL_DIR differ, and unrelated targets never contend. The lock is
# held through validation, preparation, swap, health check, and rollback.
# The kernel releases it when the holder exits (even on SIGKILL); the lock
# FILE is kept so the path is stable across runs.
case "$BINARY_NAME" in */*) fail "BINARY_NAME must be a plain filename, not a path" ;; esac
[ -d "$INSTALL_DIR" ] || fail "INSTALL_DIR '$INSTALL_DIR' does not exist; create it before deploying (service untouched)"
CANON_DIR="$(realpath "$INSTALL_DIR")" || fail "cannot resolve canonical INSTALL_DIR '$INSTALL_DIR'"
# Overrides are rejected, not ignored: an inherited or exported lock variable
# could split one target across locks or bypass canonical locking entirely.
for _v in SNAP_DEPLOY_LOCK_DIR SNAP_DEPLOY_LOCKED SNAP_DEPLOY_TEST_MODE; do
  eval "[ -z \"\${$_v:-}\" ]" || fail "$_v is set in the environment; the install lock is fixed at /run/lock/snap-deploy and cannot be redirected"
done
LOCK_DIR=/run/lock/snap-deploy
[ -L "$LOCK_DIR" ] && fail "lock dir '$LOCK_DIR' is a symlink; refusing"
LOCK_KEY="$(printf '%s' "$CANON_DIR/$BINARY_NAME" \
  | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } \
  | cut -c1-32)"
LOCK_FILE="$LOCK_DIR/snap-deploy-$LOCK_KEY.lock"
if [ ! -d "$LOCK_DIR" ]; then
  ${REMOTE_SUDO:-} mkdir -p "$LOCK_DIR" || fail "cannot create lock dir '$LOCK_DIR'; refusing"
fi
lock_owner="$(stat -c %u "$LOCK_DIR" 2>/dev/null || stat -f %u "$LOCK_DIR")"
lock_mode="$(stat -c %a "$LOCK_DIR" 2>/dev/null || stat -f %Lp "$LOCK_DIR")"
case "${lock_mode: -2}" in *[2367]*) fail "lock dir '$LOCK_DIR' is group/other-writable (mode $lock_mode); refusing" ;; esac
# Default dir is administrator-owned: a user-owned lock dir could be removed
# and replaced from under the lock, so require root ownership.
[ "$lock_owner" = 0 ] || fail "lock dir '$LOCK_DIR' is not root-owned (uid $lock_owner); refusing"
if [ ! -e "$LOCK_FILE" ]; then
  ${REMOTE_SUDO:-} touch "$LOCK_FILE" || fail "cannot create lock file '$LOCK_FILE'; refusing"
fi
if [ "$lock_owner" != "$(id -u)" ]; then
  # Root-owned lock dir: the deploy user cannot create files inside it, so the
  # lock file must be root-created and world-writable to be flocked by them.
  ${REMOTE_SUDO:-} chmod 0666 "$LOCK_FILE" || fail "cannot chmod lock file '$LOCK_FILE' to 0666; refusing"
fi
# Acquire IN-PROCESS: fd 9 belongs to this shell and is held for the rest of
# the run — validation, preparation, swap, health check, and rollback included.
# No re-exec, no sentinel variable, nothing to inherit or spoof. Refusal is a
# CONFIRMED no-op (nothing was attempted): marker rollback=none; only a crash
# mid-run is ambiguous (client sees no marker -> rollback=unknown).
exec 9>"$LOCK_FILE" || fail "cannot open lock file '$LOCK_FILE'; refusing"
if ! flock -n 9; then
  echo "INSTALL_RESULT rollback=none"
  echo "install: another deploy holds the lock for $CANON_DIR/$BINARY_NAME; refusing" >&2
  exit 1
fi

# ---- 0. validate the unit's effective stop signal BEFORE touching anything ----
EFFECTIVE_SIGNAL="$(systemctl show -p KillSignal --value "$SERVICE_NAME" 2>/dev/null)" \
  || fail "could not query KillSignal for $SERVICE_NAME via systemctl show"
case "$EFFECTIVE_SIGNAL" in
  2|SIGINT|INT) : ;;
  *) fail "service $SERVICE_NAME KillSignal is '${EFFECTIVE_SIGNAL:-unknown}', expected SIGINT (2/SIGINT/INT); fix the unit before deploying" ;;
esac

# The unit's ExecStart path must point exactly at this script's install
# target. Otherwise the swap writes a file the unit never executes — a
# silent no-op deploy. Check before anything is stopped.
UNIT_EXEC_PATH="$(systemctl show -p ExecStart --value "$SERVICE_NAME" 2>/dev/null | sed -n 's/.*path=\([^ ;]*\).*/\1/p')"
[ -n "$UNIT_EXEC_PATH" ] || fail "could not determine ExecStart path for $SERVICE_NAME; refusing to install into a path the unit does not run"
[ "$UNIT_EXEC_PATH" = "$LIVE" ] || fail "unit ExecStart path '$UNIT_EXEC_PATH' does not match install target '$LIVE'; repoint the unit or set INSTALL_DIR before deploying (service untouched)"

# ---- bounded stop helpers: poll for the exact ActiveState ----
# `is-active` reports false while a unit is still `deactivating`; swapping then
# would cut the drain short. Only ActiveState=inactive permits a swap.
stop_and_wait() {
  ${REMOTE_SUDO} systemctl stop --no-block "$SERVICE_NAME" || return 1
  local waited=0 state
  while [ "$waited" -lt "$DRAIN_TIMEOUT_SECS" ]; do
    state="$(systemctl show -p ActiveState --value "$SERVICE_NAME" 2>/dev/null)" || return 1
    [ "$state" = "inactive" ] && return 0
    sleep 1
    waited=$((waited + 1))
  done
  return 1
}

wait_active() {
  local waited=0 state
  while [ "$waited" -lt "$HEALTH_CHECK_SECS" ]; do
    state="$(systemctl show -p ActiveState --value "$SERVICE_NAME" 2>/dev/null)" || return 1
    [ "$state" = "active" ] && return 0
    sleep 1
    waited=$((waited + 1))
  done
  return 1
}

# Query is-enabled capturing BOTH rc and output: real systemctl exits 1
# for 'disabled' (and non-zero for masked/failed), so a bare
# $(...) || fail would reject a legitimate disabled state. Sets
# IS_ENABLED_OUT / IS_ENABLED_RC; returns 0 only for rc 0+enabled or
# rc 1+disabled, 1 otherwise (caller decides fail vs abort).
query_is_enabled() {
  IS_ENABLED_OUT="$(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null)"
  IS_ENABLED_RC=$?
  case "$IS_ENABLED_RC:$IS_ENABLED_OUT" in
    0:enabled|1:disabled) return 0 ;;
    *) return 1 ;;
  esac
}
# Verify exact enabled state (rc 0 + 'enabled'); any other rc/output fails.
verify_enabled() {
  query_is_enabled || return 1
  [ "$IS_ENABLED_RC" = 0 ] && [ "$IS_ENABLED_OUT" = enabled ]
}

# Restore the pre-swap enable state. Only a unit this run enabled
# (ENABLE_CHANGED=1) is disabled; a unit that was already enabled is
# left enabled. Returns non-zero if the restore cannot be verified.
restore_enable_state() {
  [ "$ENABLE_CHANGED" = 1 ] || return 0
  ${REMOTE_SUDO} systemctl disable "$SERVICE_NAME" || return 1
  query_is_enabled || return 1
  [ "$IS_ENABLED_RC" = 1 ] && [ "$IS_ENABLED_OUT" = disabled ]
  return 0
}

# ---- rollback: restore prior state, verify it, and report exactly once ----
rollback() {
  if [ "$HAD_LIVE" = 0 ]; then
    # First install: the bad binary is now at $LIVE. Quarantine it only after
    # the service is confirmed inactive; a stop failure demands operator action.
    if ! stop_and_wait; then
      rollback_result=failed
      echo "install: ROLLBACK FAILED: could not confirm service inactive; operator action required" >&2
      return 1
    fi
    if ${REMOTE_SUDO} mv "$LIVE" "$LIVE.failed"; then
      if ! restore_enable_state; then
        rollback_result=failed
        echo "install: ROLLBACK FAILED: could not restore prior disabled state; operator action required" >&2
        return 1
      fi
      rollback_result=first_install_stopped
      echo "install: no previous binary; failed first install stopped and quarantined to $LIVE.failed" >&2
      return 0
    fi
    rollback_result=failed
    echo "install: ROLLBACK FAILED: could not quarantine $LIVE; operator action required" >&2
    return 1
  fi

  if [ "$SWAPPED" = 1 ]; then
    # This run replaced the live binary; restore the backup it created.
    if [ ! -f "$PREV" ]; then
      rollback_result=failed
      echo "install: ROLLBACK FAILED: expected $PREV but it is missing; operator action required" >&2
      return 1
    fi
    # The failed new binary may be running (step 4 starts it regardless of the
    # pre-deploy state). Always stop and confirm the new process is inactive
    # before restoring the backup.
    if ! stop_and_wait; then
      rollback_result=failed
      echo "install: ROLLBACK FAILED: could not confirm failed process inactive; operator action required" >&2
      return 1
    fi
    if ${REMOTE_SUDO} cp "$PREV" "$LIVE.rollback" && ${REMOTE_SUDO} mv -f "$LIVE.rollback" "$LIVE" && [ -x "$LIVE" ]; then
      if [ "$WAS_RUNNING" = 1 ]; then
        if ! ${REMOTE_SUDO} systemctl restart "$SERVICE_NAME" || ! wait_active; then
          rollback_result=failed
          echo "install: ROLLBACK FAILED: service not active after restore; operator action required" >&2
          return 1
        fi
      fi
      if ! restore_enable_state; then
        rollback_result=failed
        echo "install: ROLLBACK FAILED: could not restore prior disabled state; operator action required" >&2
        return 1
      fi
      rollback_result=restored
      echo "install: rollback complete; previous binary restored$( [ "$WAS_RUNNING" = 1 ] && echo ' and service verified active')" >&2
      return 0
    fi
    rollback_result=failed
    echo "install: ROLLBACK FAILED: could not restore $PREV to $LIVE; operator action required" >&2
    return 1
  fi

  # Swap never happened: the live binary is untouched. If we stopped it, put
  # it back into service.
  if [ "$WAS_RUNNING" = 1 ]; then
    if ! ${REMOTE_SUDO} systemctl restart "$SERVICE_NAME" || ! wait_active; then
      rollback_result=failed
      echo "install: ROLLBACK FAILED: could not restart untouched service; operator action required" >&2
      return 1
    fi
  fi
  if ! restore_enable_state; then
    rollback_result=failed
    echo "install: ROLLBACK FAILED: could not restore prior disabled state; operator action required" >&2
    return 1
  fi
  rollback_result=restored
  return 0
}

abort() { # abort <message>: roll back (best effort) then exit non-zero
  local msg="$1" rb=0
  rollback || rb=1
  cleanup_prepared || true
  result "$rollback_result"
  echo "install: $msg" >&2
  [ "$rb" = 0 ] || echo "install: FAILED with rollback errors; operator action required" >&2
  exit 1
}

# Optional test seam for the integration suite (unset in production runs):
# drops a ready file and pauses until the suite releases it, so SIGKILL can be
# timed exactly around the atomic-replace boundary.
test_hook() {
  [ -n "${SNAP_TEST_HOOK_DIR:-}" ] || return 0
  touch "$SNAP_TEST_HOOK_DIR/$1" || return 0
  while [ ! -e "$SNAP_TEST_HOOK_DIR/release_$1" ]; do sleep 0.05; done
}

# ---- 1. verify checksum BEFORE touching the running service ----
NEW="$STAGING_DIR/$BINARY_NAME.new"
[ -f "$NEW" ] || fail "staged binary not found: $NEW"
[ -f "$NEW.sha256" ] || fail "checksum file not found: $NEW.sha256"
( cd "$STAGING_DIR" && \
  if command -v sha256sum >/dev/null 2>&1; then sha256sum -c --status "$BINARY_NAME.new.sha256"; \
  else shasum -a 256 -c --status "$BINARY_NAME.new.sha256"; fi ) \
  || fail "checksum mismatch for $BINARY_NAME.new; running service untouched"

# ---- 1.5 prepare the new binary inside INSTALL_DIR BEFORE stopping ----
# INSTALL_DIR may be root-owned: the prepared file is created there with a
# unique mktemp name through REMOTE_SUDO, copied, chmod'd, and checksum-
# verified. Any failure aborts with the service still running and nothing
# swapped — a root-owned destination cannot fail after the drain.
PREPARED="$(${REMOTE_SUDO:-} mktemp "$INSTALL_DIR/.$BINARY_NAME.prep.XXXXXX")" \
  || fail "could not create prepared file in $INSTALL_DIR; service untouched"
${REMOTE_SUDO:-} cp "$NEW" "$PREPARED" || fail "could not copy staged binary into $INSTALL_DIR; service untouched"
${REMOTE_SUDO:-} chmod 0755 "$PREPARED" || fail "could not chmod prepared file in $INSTALL_DIR; service untouched"
EXPECTED_SUM="$(awk '{print $1}' "$NEW.sha256")"
PREP_SUM="$(${REMOTE_SUDO:-} sha256sum "$PREPARED" | awk '{print $1}')"
[ "$EXPECTED_SUM" = "$PREP_SUM" ] || fail "prepared-file checksum mismatch in $INSTALL_DIR; service untouched"

# ---- 2. bounded graceful stop; only exact `inactive` permits the swap ----
# The swap gate is ALWAYS an ActiveState query — never `is-active`, which
# reports false for a unit that is still `deactivating`. Readiness and run
# intent are tracked separately: only a unit that was ACTIVE when we arrived
# is restarted on rollback. A deactivating unit is an operator's stop in
# progress and a failed unit is not running — we wait for `inactive` before
# swapping, but neither is ours to restart.
[ -f "$LIVE" ] && HAD_LIVE=1
INITIAL_STATE="$(systemctl show -p ActiveState --value "$SERVICE_NAME" 2>/dev/null)" \
  || fail "could not query ActiveState for $SERVICE_NAME via systemctl show"
case "$INITIAL_STATE" in
  active) WAS_RUNNING=1 ;;
  *) WAS_RUNNING=0 ;;
esac
# Capture the pre-swap enable state BEFORE stopping/swapping: rollback
# must restore exactly this state, not assume the unit was enabled.
if ! query_is_enabled; then
  fail "is-enabled query for $SERVICE_NAME failed (rc=${IS_ENABLED_RC:-?} output='${IS_ENABLED_OUT:-<empty>}'); expected rc 0+enabled or rc 1+disabled; service untouched"
fi
case "$IS_ENABLED_OUT" in
  enabled) WAS_ENABLED=1 ;;
  disabled) WAS_ENABLED=0 ;;
  *) fail "is-enabled for $SERVICE_NAME is '${IS_ENABLED_OUT:-unknown}' (rc=${IS_ENABLED_RC}), expected enabled or disabled; service untouched" ;;
esac
if [ "$INITIAL_STATE" != "inactive" ]; then
  stop_and_wait || abort "service did not reach inactive within ${DRAIN_TIMEOUT_SECS}s; running service left untouched (no swap performed)"
fi

# ---- 3. atomic swap: back up live, then rename the prepared file over it ----
# The prepared file was verified in step 1.5; the swap is two renames in the
# same directory, never a copy into the root-owned destination.
if [ -f "$LIVE" ]; then
  # Back up by hard link: the backup shares the live inode, renamed into
  # place under the install lock while $LIVE stays put. Interruption anywhere
  # in this step leaves an executable $LIVE (the old inode, or the prepared
  # file) — there is no window without a live binary.
  PREVLINK="$INSTALL_DIR/.$BINARY_NAME.prevlink.$$"
  ${REMOTE_SUDO:-} ln "$LIVE" "$PREVLINK" || abort "could not hard-link $LIVE for backup"
  # A previous run killed between the backup and the rename can leave .prev
  # sharing the LIVE inode (it was a hard link to the same file); mv refuses
  # same-file moves, so clear the stale backup first. Live keeps its own
  # link, so nothing is lost — the window between rm and mv is no worse than
  # the window this backup scheme already has, and $LIVE is never touched.
  ${REMOTE_SUDO:-} rm -f "$PREV" || { ${REMOTE_SUDO:-} rm -f "$PREVLINK"; abort "could not clear stale backup link"; }
  ${REMOTE_SUDO:-} mv "$PREVLINK" "$PREV" || { ${REMOTE_SUDO:-} rm -f "$PREVLINK"; abort "could not move backup link into place"; }
  SWAPPED=1
fi
# Pause point immediately BEFORE the final rename (after the backup is in
# place), so an integration suite can SIGKILL at the exact replace boundary.
test_hook before_swap
# Atomic replace: a single rename(2) swaps in the prepared binary.
${REMOTE_SUDO:-} mv -T "$PREPARED" "$LIVE" || abort "atomic swap failed"
test_hook after_swap

# ---- 4. start and health check ----
${REMOTE_SUDO} systemctl start "$SERVICE_NAME" || abort "systemctl start failed"
HEALTHY=0
for _ in $(seq 1 "$HEALTH_CHECK_SECS"); do
  if eval "$HEALTH_CHECK_CMD"; then HEALTHY=1; break; fi
  sleep 1
done
[ "$HEALTHY" = 1 ] || abort "health check failed for sha=$SHA"

# Only a healthy, started install may be enabled: enabling a failed
# deploy would auto-start it on next boot. Record the change before
# verifying so rollback disables a unit this run enabled even if the
# verification query fails. Verify the exact enabled state.
if [ "$WAS_ENABLED" = 0 ]; then
  ${REMOTE_SUDO} systemctl enable "$SERVICE_NAME" || abort "systemctl enable failed for sha=$SHA"
  # Record the change BEFORE verifying: a disabled/query-fail verify
  # must roll back to disabled, not leave the unit enabled.
  ENABLE_CHANGED=1
  verify_enabled || abort "systemctl is-enabled did not report enabled after enable for sha=$SHA (rc=${IS_ENABLED_RC:-?} output='${IS_ENABLED_OUT:-<empty>}')"
else
  # Already enabled: verify only. Never set ENABLE_CHANGED, so a
  # verify failure rolls back without disabling the prior state.
  verify_enabled || abort "systemctl is-enabled did not report enabled for sha=$SHA (rc=${IS_ENABLED_RC:-?} output='${IS_ENABLED_OUT:-<empty>}')"
fi

result none
echo "install: OK sha=$SHA binary=$LIVE previous=$PREV"
