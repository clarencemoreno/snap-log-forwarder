# Design: Two-Iteration MVP Deployment

## Context

The deployment MVP is first an operator workflow, not an application change.
It must prove that staging is repeatable and safe before production migration
or Cloud Shell orchestration begins.

Iteration 1 uses the local Mac as the invoking host. Iteration 2 introduces
separate Cloud Shell scripts only after the Mac workflow passes. Both iterations
share acceptance semantics but must not share unreviewed implementation code.

## Shared Workflow

Both platforms use the same stage order:

1. Resolve and verify a complete merged SHA.
2. Resolve the explicit target environment and VM contract.
3. Confirm IAP and operator identity.
4. Run read-only preflight.
5. Build a verified Linux x86-64 artifact on `titan-compiler-vm`.
6. Run a dry-run that changes no runtime state.
7. Run the live deployment with environment-specific approval.
8. Verify the running artifact and checkpoint state.
9. Append and verify an exact-ID canary.
10. Capture evidence and execute environment-specific cleanup.

## Exact-SHA Provenance Gate

The exact-SHA gate is shared by Mac and Cloud Shell paths and SHALL run before
host preflight, VM mutation, artifact creation, dry-run, or live deployment.

The gate requires:

1. A complete lowercase or uppercase 40-hex commit SHA supplied explicitly.
2. A fresh `git fetch --prune origin` from the invoking host.
3. Confirmation that the SHA resolves to a commit object.
4. Confirmation that the commit is an ancestor of `origin/main`.
5. Recording of the resolved 40-hex SHA and `origin/main` head in evidence.
6. Reuse of only that resolved SHA for build selection, manifest binding,
   dry-run, live deployment, and verification.

The invoking host must not silently substitute `HEAD`, `main`, `origin/main`,
a tag, a branch name, or an abbreviated SHA. A SHA that is unknown, malformed,
not a commit, unmerged, or changed between stages is refused. A second
`origin/main` fetch must not change the pinned SHA after the gate succeeds.

The gate applies to preflight and dry-run even though those modes do not
install a binary. This prevents a preview or evidence run from validating a
different revision than the one later deployed.

Refusal must occur before any VM lifecycle, service, binary, configuration,
reservation, evidence-upload, or other runtime mutation. The output must state
the failing validation rule and resolved values only; it must not print secrets.

For a live or dry-run command, all build and transfer metadata must carry the
same pinned SHA. Mismatches between the requested SHA, repository commit,
artifact manifest, and running process are fail-closed.

## IAP and SSH Access Contract

The MVP SHALL use `gcp_iap` for every staging and production VM operation.
Plain external SSH is not an approved MVP transport. The target map supplies
`GCP_PROJECT`, `GCP_ZONE`, and the bare GCE instance name; the invoking host
opens a local IAP tunnel and performs SSH or SCP through that loopback port.

Before any VM lifecycle mutation or transfer, the invoking host SHALL require:

- `gcloud` and `python3`;
- `GCP_PROJECT` and `GCP_ZONE`;
- a readable, pre-authorized OS Login SSH key;
- a valid IAP route and SSH readiness; and
- a resolved OS Login username.

Key resolution SHALL preserve the proven existing behavior:

1. `SNAP_SSH_KEY_FILE` wins and must be readable.
2. Otherwise try `$HOME/.ssh/google_compute_engine`.
3. Otherwise try `$HOME/.ssh/id_ed25519`.
4. Refuse if none is readable.

The existing MVP default user is `clydemoreno_gmail_com`. A future command may
derive or explicitly override `SNAP_SSH_USER`, but an override must be
unambiguous and must match an OS Login-authorized account. The key and account
must already be authorized; the MVP must not publish or add SSH keys.

Every IAP SSH/SCP call SHALL use:

- `IdentitiesOnly=yes`;
- `BatchMode=yes`;
- `StrictHostKeyChecking=accept-new`;
- `HostKeyAlias=<project>-<zone>-<instance>` for stable identity across fresh
  local tunnel ports; and
- a bounded tunnel/readiness wait.

Remote scripts SHALL be sent on stdin via `bash -s --`. Arguments SHALL cross
the SSH boundary as positional arguments with shell quoting/`printf %q`;
scripts and arguments must not be interpolated into remote shell source.

The MVP SHALL never call `gcloud compute ssh` or `gcloud compute scp`. It SHALL
also refuse a missing key, IAP authorization failure, unsupported transport,
unknown VM, or unauthenticated readiness before VM mutation.

## Three-Level Quoting Contract

The Mac and Cloud Shell dispatchers SHALL use three compatible quoting layers:

1. **Make layer:** export environment variables and pass values through Make
   variables. Do not interpolate values into shell command text.
2. **Python/host layer:** where Python commands invoke subprocesses, pass
   arguments as lists to `subprocess.run` or equivalent. Do not concatenate
   values into a shell command string.
3. **Remote shell layer:** use `bash -s --` with positional arguments, or use
   `shlex.quote()` for nested remote shell scripts. Interpolated values must
   be quoted separately and must not become shell syntax.

Release identity SHALL be exactly 40 lowercase hexadecimal characters.
Short, uppercase, non-hex, branch-name, tag-name, and floating `origin/main`
values are refused before IAP, build, transfer, or VM mutation.

The dispatcher tests prove local argument handling and stubbed IAP behavior,
but they do not prove real shell interpretation. Live Mac acceptance and live
Cloud Shell acceptance are separate gates:

- test a value containing spaces, a shell metacharacter, quotes, and
  `$()`/backticks only as inert data;
- verify no shell substitution, extra command, or remote syntax corruption;
- verify the exact SHA and artifact identity reach the intended VM;
- record success/failure evidence for both invoking hosts.

## Compiler-VM Artifact Contract

The compiler VM SHALL be the only host that performs the MVP release build.
The invoking Mac or Cloud Shell host SHALL not cross-build or deploy a local
macOS artifact.

For each build:

1. Use the pinned merged SHA from the exact-SHA provenance gate.
2. Create a clean build directory on `titan-compiler-vm`.
3. Fetch the pinned source into the clean directory without depending on a
   floating branch or local workspace changes.
4. Run `cargo test --locked -- --test-threads=1`.
5. Build the release binary for Linux x86-64.
6. Emit a trusted build manifest on the compiler VM, recording the full
   `GIT_SHA`, 64-hex `ARTIFACT_SHA256`, `ARCH=x86-64`, `OS=Linux`, Rust/Cargo
   versions, builder identity, build time, test result, and build timing.

The artifact and manifest SHALL be transferred to the invoking host only after
the compiler-VM checks pass. The transferred artifact SHALL be copied into a
private, mode-restricted snapshot on the invoking host. The original artifact
and manifest paths are not reopened after snapshot creation.

Before transfer and after snapshot creation, validation SHALL require:

- the manifest is a regular file and not a symlink;
- the artifact is a regular file and not a symlink;
- the manifest has no duplicate or unknown keys;
- `GIT_SHA` is a full 40-hex SHA matching the pinned deployment SHA;
- `ARTIFACT_SHA256` is a 64-hex SHA matching the snapshot's SHA-256;
- `ARCH=x86-64` and `OS=Linux`;
- the artifact identifies as an ELF 64-bit x86-64 executable;
- raw ELF fields identify `ET_EXEC`, or `ET_DYN` with a `PT_INTERP` segment;
- relocatable objects, shared libraries, Mach-O binaries, and other formats
  are refused.

The artifact is not deployable until the invoking host verifies the snapshot
and the deploy target verifies the same digest at runtime. A mismatched digest,
manifest, architecture, ELF type, or SHA is fail-closed and prevents transfer,
dry-run, or live deployment.

## Iteration 1: Local Mac Mini Targets

The local-Mac target map SHALL be one explicit data source for the values below.
It is defined in
`openspec/changes/mvp-manual-deploy/local-mac-target-map.env`.

`titan-compiler-vm` is the only MVP build host. Lima may serve as a local
integration-test environment, but it is not used to produce the deploy artifact
for staging or production. Both the local-Mac and Cloud Shell paths shall
invoke the compiler VM through IAP and copy the verified artifact back only after
its SHA, ELF type, architecture, and checksum validation pass.

| Environment | Project | Zone | VM | Service | EnvironmentFile | Install dir | Binary | GCL log |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Staging | `portfolio-manager-485109` | `us-central1-a` | `titan-compiler-vm` | `snap-log-forwarder-staging` | `/etc/default/snap-log-forwarder-staging` | `/opt/snap-staging` | `snap-log-forwarder` | `snap-log-forwarder-staging` |
| Production | `portfolio-manager-485109` | `us-central1-a` | `portfolio-manager-rust` | `snap-log-forwarder` | `/etc/snap/env` | `/opt/snap` | `snap-log-forwarder` | `titan-trader-diagnostics` |

All local-Mac scripts and Make targets must reject an unknown environment
instead of inferring values from another target. VM access must use
`gcp_iap`; direct SSH outside IAP is not valid for the target map.

## Iteration 2: Cloud Shell Target Map

The Cloud Shell target map SHALL be one explicit data source for the values
below. It is defined in
`openspec/changes/mvp-manual-deploy/cloud-shell-target-map.env`.

| Environment | Project | Zone | VM | Service | EnvironmentFile | Install dir | Binary | GCL log |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Staging | `portfolio-manager-485109` | `us-central1-a` | `titan-compiler-vm` | `snap-log-forwarder-staging` | `/etc/default/snap-log-forwarder-staging` | `/opt/snap-staging` | `snap-log-forwarder` | `snap-log-forwarder-staging` |
| Production | `portfolio-manager-485109` | `us-central1-a` | `portfolio-manager-rust` | `snap-log-forwarder` | `/etc/snap/env` | `/opt/snap` | `snap-log-forwarder` | `titan-trader-diagnostics` |

Cloud Shell scripts must use the same explicit target contract as the Mac
workflow, but may implement host-specific IAP, evidence, authentication, and
setup behavior. Unknown environments, incomplete mappings, direct SSH, and
cross-environment value substitution must be refused.

The Mac implementation should expose small Make targets for independent use:

- Host and tool preflight.
- Staging preflight.
- Staging dry-run.
- Staging live deploy.
- Staging canary and checkpoint verification.
- Staging rollback drill.
- Production preflight.
- Production dry-run.
- Production live deploy.
- Production canary and checkpoint verification.

The exact target names are implementation details; all targets must accept an
explicit SHA and environment rather than silently resolving a branch.

The staging mini targets should compose into one Mac staging target. The
production mini targets should compose into one Mac production target.

The local implementation must build and test on `titan-compiler-vm`. It must
not attempt to deploy the Mac artifact or obtain a Linux artifact from Lima.

## Iteration 1: Staging Flow

1. Confirm that `titan-compiler-vm` is available and the staging contract passes
   preflight.
2. Pin and record one exact full SHA.
3. Build and test a Linux x86-64 release artifact on `titan-compiler-vm`.
4. Run staging dry-run.
5. Run the live staging deployment.
6. Verify the running process matches the artifact.
7. Capture pre-canary checkpoint metadata.
8. Append a unique canary record.
9. Observe the exact ID in Cloud Logging within five minutes.
10. Require post-canary checkpoint metadata to be populated and changed.
11. Execute the forced health-failure rollback drill.
12. Verify forwarding resumes after recovery.
13. Stop the staging service and VM, then verify `TERMINATED`.

## Production Approval Gates

Production SHALL require two independent, recorded decisions:

1. **Migration approval:** authorizes migration of the legacy unit and
   EnvironmentFile on `portfolio-manager-rust`.
2. **Live-deploy approval:** authorizes the transaction that swaps and starts
   the approved Linux artifact after migration and dry-run succeed.

Migration approval does not authorize a live deploy. Live-deploy approval does
not authorize migration before migration preflight and baseline verification
complete.

Both approvals SHALL identify the exact merged SHA, target VM, timestamp,
approving operator, and evidence or decision record. Staging acceptance is a
prerequisite for requesting either production approval.

## Iteration 1: Production Flow

Production begins only after:

- staging acceptance passes;
- migration approval is explicit and separate;
- the production runtime contract is backed up and validated;
- production migration dry-run/preflight passes; and
- the live production approval is explicit.

### Verified Legacy Production State

Production is currently a legacy layout, confirmed read-only over IAP:

| Item | Observed value |
| --- | --- |
| VM state | `RUNNING` |
| Service | `snap-log-forwarder`, active and enabled |
| Binary | `/usr/local/bin/snap-log-forwarder` |
| Running digest | `e5b0fce3c64aba66b4524bc4dbce1b4d3009e1333f5014ea0d1313d31c0a3604` |
| EnvironmentFile | `/etc/default/snap-log-forwarder` |
| Checkpoint | `/var/lib/snap-log-forwarder/checkpoints.json` |
| Contract directories | `/opt/snap` and `/etc/snap` absent |
| Lock tmpfiles | `/etc/tmpfiles.d/snap-deploy.conf` absent |
| KillSignal | `SIGINT` |
| TimeoutStopSec | `45s` |

The unit also contains preserved directives such as `User`, `Group`,
`Restart`, `RestartSec`, `After/Wants`, hardening directives, and
`StateDirectory=snap-log-forwarder`. The migration must explicitly preserve
or map these directives; it must not write a fresh unit by default.

### Required Migration Sequence

Before any production mutation:

1. Obtain migration approval separately from live-deploy approval.
2. Capture and verify the read-only baseline.
3. Parse the legacy EnvironmentFile without sourcing it.
4. Refuse legacy/non-canonical keys unless explicitly mapped.
5. Preserve the checkpoint file and source identity; never delete or reset it.
6. Create `/opt/snap` and `/etc/snap` only as the contract directories require.
7. Provision `/etc/tmpfiles.d/snap-deploy.conf` and apply it for `/run/lock`.
8. Migrate the EnvironmentFile to `/etc/snap/env` as a root-owned `0600` file.
9. Seed `/opt/snap/snap-log-forwarder` from the verified on-disk/running legacy
    binary bytes before changing `ExecStart`.
10. Edit only `ExecStart`, `EnvironmentFile`, `KillSignal`, and
    `TimeoutStopSec` in the existing unit unless a drop-in/unsupported layout
    requires refusal.
11. Preserve `User`, `Group`, `Restart`, `RestartSec`, `After`, `[Install]`,
    hardening directives, and any supported runtime directives.
12. Run `systemd-analyze verify` or the available unit validator.
13. Run `daemon-reload` without stopping or restarting the production service.
14. Verify `systemctl show` reflects the new contract while the running process
    still executes `/usr/local/bin/snap-log-forwarder`.
15. Run production preflight and dry-run after migration.
16. Obtain separate live-production approval before any binary swap.

Migration shall refuse if the baseline cannot be verified, the legacy file
contains unmapped keys, the running executable does not match the on-disk
legacy binary, the checkpoint is missing, the existing layout already matches,
or sudo/lock/validation preconditions fail.

The production flow is otherwise the same: exact SHA, verified artifact,
preflight, dry-run, live deployment, process digest, canary, checkpoint
advancement, evidence, and VM-running verification.

The production VM must remain running. Only the service lifecycle is managed.

### Production implementation order

1. Complete the Mac production mini targets and compose them through
   `mvp-deploy PLATFORM=mac ENVIRONMENT=production SHA=<full-merged-sha>`.
   Default dispatch performs read-only preflight and dry-run. A live invocation
   requires `LIVE=1`, successful migration evidence and a separate recorded
   live-deploy approval. Keep migration as an explicit operation with its own
   recorded approval; it never follows automatically from `LIVE=1`.
2. Prove the Mac contract with stubbed IAP tests and owner-coordinated production
   acceptance. Record the exact SHA, migration backup reference, approval records,
   process digest, canary, checkpoint advancement and VM-running evidence.
3. Implement Cloud Shell host checks and production mini targets against that
   proven contract. Reuse reviewed remote helpers and IAP transport boundaries.
   Keep Cloud Shell setup and evidence handling separate from Mac setup.
4. Verify Cloud Shell with stubs first. Hand the owner the exact SHA and
   commands for live acceptance. Record the result separately for each host.

Migration preflight SHALL inspect the effective unit and environment-file
contract without printing secret values. Before any approved change, retain
protected backups and verify the intended target and restore procedure. Refuse
unknown unit layouts, missing required configuration or ambiguous backups.
Migration preserves unrelated configuration and never deploys a binary or
restarts the service. Recovery uses the recorded backup under explicit
operator control.

Production uses the existing installer, exact-ID canary, process-digest and
checkpoint checks. It must not start, stop or change the infrastructure of the
production VM.
The shared compiler reservation and cleanup remain owned by the existing build
workflow. No production approval or live result is implied by offline tests.

## Iteration 2: Cloud Shell

Cloud Shell implementation will be isolated in separate scripts and Make targets.
It may reuse repository helpers only after the shared behavior is reviewed and
tested.

Cloud Shell-specific work includes:

- Linux host and tool setup.
- Operator GCP authentication.
- IAP tunnel handling.
- Evidence upload or a documented approved alternative.
- Cloud Shell setup/bootstrap.
- VM lifecycle and reservation behavior only if the approved MVP requires them.

The Cloud Shell mini targets must expose the same stages as the Mac mini targets:
preflight, artifact preparation, dry-run, live deploy, canary/checkpoint
verification, drill, and cleanup.

## Consolidated Commands

After both iterations are proven, the final interface should be:

```text
make mvp-deploy PLATFORM=mac ENVIRONMENT=staging SHA=<full-merged-sha>
make mvp-deploy PLATFORM=mac ENVIRONMENT=production SHA=<full-merged-sha>
make mvp-deploy PLATFORM=cloud-shell ENVIRONMENT=staging SHA=<full-merged-sha>
make mvp-deploy PLATFORM=cloud-shell ENVIRONMENT=production SHA=<full-merged-sha>
```

Until the common command exists, platform-specific consolidation targets may
be used:

```text
make mvp-mac-staging SHA=<full-merged-sha>
make mvp-mac-production SHA=<full-merged-sha>
make mvp-cloud-shell-staging SHA=<full-merged-sha>
make mvp-cloud-shell-production SHA=<full-merged-sha>
```

## Failure and Cleanup

Staging and production must define separate cleanup behavior:

- Staging failure: stop the service, stop the VM, confirm `TERMINATED`, and
  retain unresolved evidence or reservation state for operator reconciliation.
- Production failure: leave the VM running, use existing installer rollback
  semantics where applicable, and preserve evidence for investigation.

Ambiguous outcomes are not success. The operator must be given a failing stage,
durable output, and the exact next reconciliation action.

## Outcome and Cleanup Contract

Every MVP command SHALL classify its final outcome as one of:

1. **Success:** all required preflight, build, dry-run, deployment, digest,
   canary, checkpoint, and environment cleanup checks passed.
2. **Confirmed failure or rollback:** the command has a valid failure marker or
   verified rollback state and a specific failing stage.
3. **Ambiguous:** the command lost IAP/SSH, the installer exited without a
   valid result marker, cleanup could not be confirmed, evidence could not be
   preserved, or VM/service state could not be determined.

No exit code, marker, or remote output alone establishes success. Success
requires the complete acceptance set for the selected environment.

The installer result markers are binding for rollback state:

- `rollback=none`: no prior binary swap or rollback was required;
- `rollback=restored`: an existing binary and prior service state were restored;
- `rollback=first_install_stopped`: a first install stopped without a prior
  binary restoration target;
- `rollback=failed`: rollback itself failed;
- no valid marker or a lost connection: `rollback=unknown`.

`rollback=unknown` SHALL be treated as ambiguous. The MVP SHALL retain staging
directories and evidence needed for manual reconciliation and SHALL NOT claim
the service or binary state is healthy.

### Staging cleanup

For success or confirmed failure, staging cleanup SHALL:

1. stop `snap-log-forwarder-staging`;
2. verify the systemd ActiveState is inactive;
3. stop `titan-compiler-vm`;
4. poll until GCE reports `TERMINATED`;
5. clear only approved stale termination scheduling if required;
6. release or retain reservation state according to its exact ownership and
   verification state.

If VM stop or `TERMINATED` verification fails, cleanup is ambiguous and the
staging reservation or VM lifecycle state is retained for operator
reconciliation. A stopped service combined with an unknown VM state is not
success.

### Production cleanup

The production VM SHALL remain running. Production cleanup SHALL:

- leave `portfolio-manager-rust` in `RUNNING` state;
- stop and restart only the Snap service when that is the installer contract;
- preserve evidence and rollback state;
- never stop or terminate the production VM as deploy cleanup.

If production installer outcome or service state is unknown, the MVP SHALL
report ambiguous state and leave the VM running. It SHALL not automatically
stop the VM or attempt ad hoc recovery.

### Abort and operator interruption

An operator interrupt, parent process termination, or signal SHALL enter the
same cleanup classifier. Pre-mutation aborts shall avoid VM lifecycle changes.
After mutation starts, cleanup shall report and execute the environment-specific
stop rules and shall not continue to later deployment stages.

If cleanup itself is interrupted or cannot verify state, the output SHALL report
the exact stage and retain evidence. It SHALL give the next reconciliation action
instead of retrying or guessing.

## Canary and Checkpoint Acceptance

The MVP SHALL define canary acceptance as a two-gate operation:

1. exact Cloud Logging record delivery; and
2. checkpoint progress for the approved watched source.

Immediately after a verified live deploy, the operator SHALL capture the
checkpoint metadata from `CHECKPOINT_PATH` in the selected EnvironmentFile.
It SHALL be populated and not `unavailable`.

The MVP SHALL append one unique JSONL record to the first configured watched
source. The record SHALL include a unique `canary_id` derived from the pinned
SHA and deployment time. It SHALL append through the deployed service contract;
it must not write an arbitrary local file or an unrelated log.

Within five minutes, the acceptance command SHALL query the exact environment
target for:

- project: the selected target project;
- log: staging `snap-log-forwarder-staging` or production
  `titan-trader-diagnostics`;
- source: the approved watched source; and
- payload: the exact `jsonPayload.canary_id` value.

A newer, unrelated, replayed, or stale record SHALL NOT satisfy the gate.
No Cloud Logging record, timeout, query error, or ambiguous result is success.

After exact-ID delivery is observed, the MVP SHALL reread the checkpoint file
and compare it with the pre-deploy capture. The post-deploy value SHALL be
populated and SHALL differ from the pre-deploy value. For stronger replay
acceptance, the relevant source offset SHALL reach or pass the canary record's
end byte when the checkpoint format exposes that offset.

The following are individually insufficient:

- a matching log timestamp;
- a recent unrelated log;
- a changed log size or count;
- checkpoint size or mtime changed for an unrelated reason;
- pre-deploy or post-deploy checkpoint metadata that is empty or unavailable;
- unchanged checkpoint metadata.

Both gates must pass. If exact-ID delivery passes but checkpoint progress fails,
the deploy is unaccepted and follows the environment's cleanup/reconciliation
path. If the checkpoint passes but no exact ID is observed within five minutes,
the deploy is unaccepted. Ambiguous Cloud Logging or checkpoint reads must be
reported as unknown, never as success.

A canary is successful only when both conditions pass:

- the exact unique canary ID is observed in Cloud Logging; and
- checkpoint metadata is populated and differs between pre- and post-deploy
  observations.

Log timestamp alone or checkpoint metadata alone is insufficient.

## Refusals

Both platforms must refuse:

- an unknown or abbreviated SHA;
- an unmerged SHA;
- a macOS or otherwise non-Linux artifact for live deployment;
- a mismatched artifact checksum or manifest;
- direct SSH outside IAP;
- unknown or incomplete environment targets;
- live production without explicit approval;
- mutation after failed preflight or dry-run;
- uncertain VM cleanup or rollback claims.

## Alternatives and Tradeoffs

The Mac-first iteration reduces host ambiguity and proves the MVP before
Cloud Shell automation. The Mac is only the invoking host; `titan-compiler-vm`
is the required Linux builder. This is an intentional limitation on the Mac.
The Cloud Shell iteration adds host setup and evidence machinery but should not
reintroduce parallel installer logic or weaken the shared acceptance gates.
