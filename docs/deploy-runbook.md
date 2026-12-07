# Deploy Runbook — snap-log-forwarder → trader VM

This is the operator procedure for the compiler-VM-only deploy path (OpenSpec
change `compiler-vm-deploy`). The scripts do the heavy lifting; this runbook
is what a human does around them.

**Honest status:** as of this writing the deploy path has only ever been
exercised against local stubs (`make test-deploy`, 53 checks). It has never
run against a real runtime VM. The first real execution is task **3.1**
(dry-run) followed by the first live deploy.

---

## 0. Prerequisites (one-time)

On the **compiler VM** (build/staging box, NOT the runtime VM):

- Repo cloned; `origin` reachable; `cargo` toolchain working (`make test` green).
- SSH key for the runtime VM present; `ssh <TRADER_HOST> true` succeeds
  non-interactively. No deploy credentials live in this repo.
- `shellcheck` installed (`make deploy-lint` must pass).

On the **runtime VM** (trader VM, e2-micro), one-time:

- `/opt/snap` exists and is owned by the deploy user.
- The systemd unit exists with **`KillSignal=SIGINT`** (the app handles
  SIGINT, drains up to 30 s; SIGTERM would kill it mid-drain). `deploy.sh`
  verifies this at deploy time and aborts the deploy if it is wrong.

Reference unit (`/etc/systemd/system/snap-log-forwarder.service`):

```ini
[Unit]
Description=snap-log-forwarder
After=network-online.target

[Service]
ExecStart=/opt/snap/snap-log-forwarder
KillSignal=SIGINT
TimeoutStopSec=35
Restart=on-failure
EnvironmentFile=/etc/snap/env

[Install]
WantedBy=multi-user.target
```

`deploy.sh` does not manage env/secrets; `/etc/snap/env` is the operator's.

---

## 1. Pick the SHA

Deploy only a SHA that is on `origin/main`. The script enforces this
(provenance gate) and refuses unmerged commits — you cannot bypass it, but
don't try.

```bash
git -C ~/snap-log-forwarder pull --ff-only origin main
git log --oneline -1 origin/main     # this SHA is the deploy target
```

## 2. Dry run (task 3.1)

```bash
cd ~/snap-log-forwarder
make deploy-dry-run SHA=<merged-sha> TRADER_HOST=<user@internal-ip>
```

The dry run verifies provenance, runs the test suite, builds release, and
computes the checksum — but does not transfer or touch the runtime VM.
Confirm the final line is `dry-run: would transfer …` and exit code is 0.

## 3. Live deploy

```bash
make deploy-live SHA=<merged-sha> TRADER_HOST=<user@internal-ip>
```

`deploy.sh` then performs, end to end:

1. Provenance gate (SHA must be an ancestor of `origin/main`).
2. Clean build from `git archive` of the SHA (working tree untouched).
3. `cargo test -- --test-threads=1` — deploy aborts if tests fail.
4. Release build; sha256 of the binary is logged.
5. Transfer to per-run staging dir on the runtime VM under `flock -n`
   (concurrent deploys cannot cross artifacts).
6. Remote `install.sh`: verifies checksum **before** touching the service,
   validates `KillSignal`, drains via `ActiveState=inactive` gate, atomic
   swap with `.prev` backup, starts, health-checks, and rolls back with
   `rollback=<outcome>` auditing on any failure.

Success looks like a `deploy OK sha=… rollback=none` line in `deploy.log`.

## 4. Verify after deploy

On the runtime VM:

```bash
systemctl status snap-log-forwarder        # active (running)
journalctl -u snap-log-forwarder -n 20     # delivering, no errors
cat /opt/snap/deploy-checkpoint.json        # or CHECKPOINT_PATH: offsets advancing
sha256sum /opt/snap/snap-log-forwarder      # matches the deployed checksum
```

## 5. Record evidence (closes task 3.1)

Append to `openspec/changes/compiler-vm-deploy/tasks.md` under 3.1:

```
*Evidence (YYYY-MM-DD): dry-run + live deploy of <sha>; binary sha256 <sum>;
health check <result>; deploy.log lines: <paste OK line>; rollback path not
exercised in prod (covered by harness T3/T9/T12/T13).*
```

---

## Failure playbook

The install is transactional. If any step after the swap fails, `install.sh`
automatically restores `.prev` and audits `rollback=restored|failed|…`.

- **`deploy FAILED … rollback=none`** — failure before anything on the
  runtime VM changed. Safe; fix cause, redeploy.
- **`rollback=restored`** — bad binary reverted automatically; service is on
  the previous version. Investigate before redeploying.
- **`rollback=failed` or "operator action required"** — automatic recovery
  did not fully succeed. Do NOT redeploy. On the runtime VM:

  ```bash
  systemctl status snap-log-forwarder        # is it running? on what binary?
  sha256sum /opt/snap/snap-log-forwarder*    # live vs .prev
  cp /opt/snap/snap-log-forwarder.prev /opt/snap/snap-log-forwarder   # manual restore if needed
  systemctl restart snap-log-forwarder
  ```

- **`KillSignal … expected SIGINT`** — the unit file on the runtime VM is
  wrong; fix the unit (`systemctl daemon-reload`), then redeploy.
- **Drain timeout** — the service did not reach `inactive` within
  `DRAIN_TIMEOUT_SECS` (default 30). The running service is untouched.
  Investigate why the app hangs on SIGINT (30 s app drain budget).

Audit trail: `deploy.log` in the repo (compiler VM) records every stage,
SHA, checksum, operator, and rollback outcome on both machines' paths.