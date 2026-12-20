# Atomic Swap Design

How `deploy/install.sh` replaces the live binary without leaving the live
path missing or partially written during an upgrade. The steps below follow
the named phases in `deploy/install.sh`; line numbers are omitted so this
note stays useful as the implementation evolves.

## The swap — filesystem snapshots at each step

```
 INSTALL_DIR  (same filesystem/dir — renames are atomic within it)
─────────────────────────────────────────────────────────────────────

 STEP 1  prepare (before the service is stopped)
 ─────────────────────────────────────────────────────────────────
   snap-log-forwarder          inode A  "OLD"      ← service runs this
   .snap-log-forwarder.prep.X7q2   inode B  "NEW"  ← checksum-verified copy

 STEP 2  back up by HARD LINK
 ─────────────────────────────────────────────────────────────────
   ln LIVE .prevlink.$$   →  creates 2nd name for inode A
   mv .prevlink.$$ → .prev

   snap-log-forwarder          ┐
   snap-log-forwarder.prev     ┘ BOTH names → inode A "OLD"   ← still live

 STEP 3  atomic replace
 ─────────────────────────────────────────────────────────────────
   mv -T .prep.X7q2 snap-log-forwarder        ONE rename(2) syscall

   snap-log-forwarder           inode B "NEW"     ← service starts this
   snap-log-forwarder.prev      inode A "OLD"     ← rollback target
```

## Why each part exists

**Hard link backup (STEP 2)** — the key trick. `ln` gives the *same inode*
a second directory name. The provisioner then renames that new link to
`.prev`; it never removes `$LIVE`, which keeps pointing at inode A throughout
the backup step.
The pre-`c03e9a3` design did `mv LIVE → .prev` first, leaving a window
where `$LIVE` didn't exist — a crash there meant no binary at all.

**`mv -T` (STEP 3)** — a single `rename(2)`. Kernel-guaranteed atomic
within a directory: any observer sees either the full OLD or the full NEW
binary, never a partial file or a missing path. (`-T` forces "treat target
as a file", so `mv` can't accidentally swap *into* `$LIVE` if it were a
directory. GNU coreutils only — fine on the runtime VM (Debian 13); BSD/
macOS `mv` lacks `-T`.)

**Prepare before stop** — STEP 1 happens while the service is still
running, so the expensive/fragile work (mktemp, copy, checksum) can't take
down a healthy service. The service is only stopped once everything needed
for the swap is already on disk.

**Rollback paths** — because `.prev` is an independent *name for the old
inode*, restore doesn't depend on `$LIVE`'s state:

```
 failure after swap  →  cp .prev .rollback && mv -f .rollback LIVE
                       (copy+rename, never writes LIVE in place)
 failure, no .prev   →  mv LIVE LIVE.failed   (quarantine)
                       first install never served a broken binary
```

## Failure handling around the swap

```
 time ──────────────────────────────────────────────▶
        STEP 1      STEP 2       swap command     STEP 3
  ┌────────────┬──────────────────┬──────────────┬─────────┐
  │ old running │  LIVE=OLD        LIVE=OLD      LIVE=NEW  │
  │             │  (old inode +    executable,   (service  │
  │             │   .prev linked)  .prev safe    after     │
  │             │                  → rollback    swap)     │
  └────────────┴──────────────────┴──────────────┴─────────┘
        During replacement, LIVE remains an executable old or new binary.
```

T23 makes the `mv -T` operation fail (`STUB_FAIL_MV_T=1`) and asserts exit 1,
`$LIVE` still `OLD` and executable, `.prev` holds the old content, no
`.prep.*` temp file remains, and the service is restored (`running`). This is
an injected command failure, not a process-kill or power-loss test.

After replacement, a failed service start or health check triggers rollback.
For an upgrade, rollback restores from `.prev` and verifies `[ -x "$LIVE" ]`;
for a first install, there is no `.prev`, so the failed binary is quarantined
instead of being left in service.
