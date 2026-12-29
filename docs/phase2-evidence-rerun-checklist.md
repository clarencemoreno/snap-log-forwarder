# Phase 2 evidence re-run checklist (Cloud Shell)

One-line make commands only. Defaults (project, zone, instance,
`GCL_PROJECT_ID`, deploy SHA) live in `deploy/phase2-rerun.sh` —
override on the command line only if needed. Each step saves
sanitized output to `evidence/phase2-rerun/`. Never paste secrets,
tokens, or `/etc/snap/env` values into the saved files or chat.

## Setup (once)

```bash
cd ~/snap-log-forwarder && git pull --ff-only
```

`COMPILER_VM_RESERVATION_HELPER` is auto-detected from common
Titan-Infra checkout locations (explicit export still wins).
`SNAP_SSH_USER` defaults to `whoami` — the OS Login identity used
when connecting without `--user`; export it only to override.

## Run

```bash
make phase2-acquire    # 2.1 reservation
make phase2-start      # start VM (clears stale termination schedule)
make phase2-baseline   # 0.3a post-provisioning baseline
make phase2-provision  # 2.2 provision.sh
make phase2-verify     # 2.2a / 2.3 checks
make phase2-preflight  # 2.4 --preflight-only
make phase2-dryrun     # 2.5 dry-run
make phase2-stop       # stop, verify TERMINATED, release reservation
```

Or the whole sequence in one go:

```bash
make phase2-all
```

If any step fails or the outcome is ambiguous, **retain the
reservation** and report — do not retry blindly.

## Hand back

Commit `evidence/phase2-rerun/` (sanitized) and tell me the commit
SHA. I will check off 0.3a, 2.1, 2.2, 2.2a, 2.3, 2.4, 2.5 with the
artifact paths. Tasks 2.6 and 2.7 are already checked in
`tasks.md` (Dec 26 evidence); this checklist covers only the
2.1–2.5 evidence re-run. Do not re-run 2.6/2.7 from this checklist
— the 2.8 drill (`make drill-health-failure-staging`) requires a
prior running, enabled 2.6 install and a pinned
`KNOWN_GOOD_SHA256` (64 hex) matching both the running process and
the live binary.
