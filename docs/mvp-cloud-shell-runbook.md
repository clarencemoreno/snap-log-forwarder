# MVP Cloud Shell Runbook

This is the separate Google Cloud Shell implementation for the MVP. It does not
replace or copy the local-Mac entry points; it consumes the shared target
contract and uses the reviewed IAP wrapper.

## Primitives

```bash
make mvp-cloud-shell-host-preflight
make mvp-cloud-shell-staging-preflight SHA=<full-40-hex-merged-sha>
make mvp-cloud-shell-staging-dry-run SHA=<full-40-hex-merged-sha>
```

`host-preflight` verifies Linux, required tools, a readable pre-authorized SSH
key, gcloud configuration, and IAP SSH identity resolution. The staging
preflight and dry-run commands use `cloud-shell-deploy.sh` in read-only modes.
They do not start, stop, or transfer to a runtime VM.

## One-Command Dispatcher

Use the same `mvp-deploy` interface from Cloud Shell:

```bash
make mvp-deploy PLATFORM=cloud-shell ENVIRONMENT=staging SHA=<full-40-hex-merged-sha>
make mvp-deploy PLATFORM=cloud-shell ENVIRONMENT=staging SHA=<full-40-hex-merged-sha> LIVE=1
```

With no `LIVE=1`, the dispatcher runs staging preflight followed by staging
dry-run and cannot mutate the runtime VM. `LIVE=1` requires the evidence bucket
and uses the existing reviewed live staging wrapper.

Production dispatch remains fail-closed until migration approval, migration
implementation, and live-production approval are complete.

## Bootstrap

Run the existing reviewed setup only when dependencies are missing:

```bash
make cloud-shell-setup
```

Bootstrap may install shellcheck and Rust/Cargo in Cloud Shell. It must not
mutate a runtime VM or publish SSH keys.

## Evidence and Refusal

Live Cloud Shell staging/production behavior remains unavailable until Iteration
2 staging mini targets and acceptance pass. Read-only targets must fail before
mutation if:

- the SHA is absent or not 40 hex characters;
- the target map is missing;
- gcloud or IAP tooling is unavailable;
- no pre-authorized key is readable;
- the host is not Linux; or
- direct SSH or VM mutation is attempted.
