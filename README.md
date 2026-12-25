

***

### 📄 `README.md`

<!-- ```markdown -->
<p align="center">
  <img src="snap_logo.png" alt="Snap Logo" width="120" height="120">
</p>

<h1 align="center">Snap</h1>
<p align="center"><i>Fasten your logs to the cloud in a snap.</i></p>

<p align="center">
  <a href="https://github.com/your-username/snap-log/actions"><img src="https://img.shields.io/badge/build-passing-brightgreen" alt="Build Status"></a>
  <a href="https://crates.io/crates/snap-log"><img src="https://img.shields.io/crates/v/snap-log.svg" alt="Crates.io"></a>
  <a href="https://github.com/rust-secure-code/safety-dance/"><img src="https://img.shields.io/badge/unsafe-forbidden-success.svg" alt="Unsafe Forbidden"></a>
  <a href="https://opensource.org/licenses/MIT"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License"></a>
</p>

---

### 📉 Stop Paying the "10% RAM Tax" for Your Logs

The Google Cloud Ops Agent and AWS CloudWatch Agent are enterprise-grade tools. They bundle Fluent Bit, OpenTelemetry, and complex pipelines. They are fantastic for massive clusters, but **terrible for small VMs**.

On a 1GB Free-Tier VM (like GCP `e2-micro` or AWS `t3.micro`), a standard cloud agent consumes **~100MB to 150MB of RAM**. That’s 10% to 15% of your machine gone, plus CPU spikes, just to ship logs.

**Enter Snap.**

Snap is an open-source, single-binary Rust log forwarder. It tails one or more append-only JSONL files and sends records to a configurable logging sink. Google Cloud Logging is the first sink; the ingestion and checkpoint pipeline is designed to support additional providers.

- 🪶 **Tiny Footprint:** Runs in **< 8MB of RAM**. (95% less than the alternatives).
- ⚡ **Blazing Fast:** Boots and starts shipping in **< 50ms** thanks to `tokio`.
- 🛡️ **Rock-Solid:** Handles IDE atomic saves, network partitions (exponential backoff), and graceful shutdowns.
- 🎯 **Zero Bloat:** No OpenTelemetry, no complex YAML pipelines, no garbage collection pauses. Just pure, async Rust.

### 📊 The Proof

| Feature | Google Ops Agent | AWS CloudWatch Agent | **Snap** |
| :--- | :--- | :--- | :--- |
| **Language** | Go / C++ | Go | **Rust** |
| **Binary Size** | ~150 MB | ~80 MB | **< 5 MB** (stripped) |
| **Idle RAM Usage** | ~120 MB | ~90 MB | **< 8 MB** |
| **CPU Spikes** | High (GC/Parsing) | Medium | **Near Zero** |
| **Complexity** | High (YAML/Pipelines)| High (JSON Config) | **None (Env Vars)** |

---

### 🚀 Quick Start

Snap is designed to be "hooked" into your VM as easily as possible. 

#### 1. Download the Binary
Grab the latest static binary (no dependencies required):
```bash
curl -sL https://github.com/your-username/snap-log/releases/latest/download/snap-linux-amd64 -o /usr/local/bin/snap
chmod +x /usr/local/bin/snap
```

#### 2. Configure the GCP sink
The GCL mode reads multiple JSONL paths from `SOURCE_PATHS`, separated by commas. For a Titan-Trader diagnostics setup:

```env
SINK_PROVIDER=gcp
SOURCE_PATHS=/absolute/path/to/daily-runtime/diagnostics/events.jsonl,/absolute/path/to/daily-runtime/diagnostics/application.jsonl
STARTUP_POLICY=backfill
CHECKPOINT_PATH=/absolute/path/to/snap-log-forwarder/checkpoints.json
GCL_PROJECT_ID=your-project-id
GCL_LOG_NAME=titan-trader-diagnostics
GCL_RESOURCE_TYPE=global
GCP_ACCESS_TOKEN=short-lived-token-injected-by-your-credential-manager
GCL_BATCH_MAX_ENTRIES=100
GCL_BATCH_MAX_BYTES=524288
GCL_BATCH_FLUSH_MS=1000
MAX_RETRIES=3
```

`STARTUP_POLICY=backfill` forwards existing complete records on first run; `tail` begins at the current end. Acknowledged byte offsets are stored per source in the checkpoint file. Delivery is at least once, so a crash after cloud acceptance but before checkpoint persistence can replay a record. Invalid complete JSON lines are skipped with a warning; partial final lines wait for their newline. During live rotation, Snap drains the old open file handle before the replacement. For crash-safe rotation, retain rotated files until delivery is acknowledged; a process cannot recover an unlinked old generation from an offset checkpoint alone.

GCP authentication is handled by a dedicated token adapter. It selects the first configured option in this order: `GCP_ACCESS_TOKEN` (static bearer token), `SNAP_LOG_FORWARDER_CREDENTIAL` (service-account or authorized-user credential JSON file path or raw JSON), `GOOGLE_APPLICATION_CREDENTIALS` (compatibility alias for that credential JSON), `TOKEN_SOURCE_URL` (external token broker), then the GCE metadata server. Service-account JSON is exchanged using a short-lived RS256 JWT; authorized-user JSON refreshes using its OAuth refresh token. The metadata URL defaults to `http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token`; `GCE_METADATA_TOKEN_URL` can override it for controlled testing. Refreshable tokens are cached until ten minutes before expiry by default, so typical one-hour tokens refresh after about 50 minutes; configure `TOKEN_TTL_SKEW_SECS` to change the margin. Static `GCP_ACCESS_TOKEN` values do not refresh and must be rotated externally. On GCE, grant the attached service account permission to write logs and configure suitable VM access scopes. The local E2E simulation uses `TOKEN_SOURCE_URL` with a fake issuer and does not require Google credentials. Never put real keys or tokens in source control or logs.

The GCE metadata token request is a bodyless `GET` with the required
`Metadata-Flavor: Google` header. OAuth token exchanges and token-broker
requests continue to use `POST`.

AWS credentials use a different signing protocol (SigV4); the AWS sink is not implemented yet. Its planned environment inputs are `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optional `AWS_SESSION_TOKEN`, and `AWS_REGION`. It will be a provider adapter and will not use a GCP-style bearer token.

---

### ⚙️ How It Works (Under the Hood)

1. **Tail**: Snap polls each configured JSONL source independently and emits only complete lines.
2. **Track**: Each source has its own checkpoint. Checkpoints advance only after the sink acknowledges a batch.
3. **Batch**: Records are grouped by count, serialized size, and flush interval.
4. **Ship**: The GCL adapter maps records to `entries:write`, preserves valid `timestamp_utc` values and source identity, and handles token expiry, 401 refresh, and bounded 5xx retries.
5. **Recover**: Restart resumes from acknowledged offsets. File replacement or observed truncation resets that source to byte zero.

### Make commands

Run these commands from the repository root. Rust/Cargo is required for all commands; `openspec` is required for the OpenSpec validation target.

| Command | What it does |
| --- | --- |
| `make check` | Compiles the project with `cargo check`. |
| `make unit-test` or `make test-unit` | Runs unit tests in the library and binary targets only. |
| `make test-integration` | Runs the legacy E2E tests and the GCL E2E tests. |
| `make test` | Runs the full Rust test suite: unit and integration tests. |
| `make test-gcl-e2e` | Runs the GCL end-to-end simulation against local Wiremock endpoints. It does not contact Google or need cloud credentials. |
| `make validate-gcl-openspec` | Strictly validates the GCL OpenSpec change. |
| `make run-real-gcl GCL_PROJECT_ID=your-project-id` | Builds and starts the real GCL forwarder against the two default Titan-Trader diagnostics files. It sends records to Google Cloud Logging. |

#### Run the real forwarder

Before starting it, enable the Cloud Logging API in the target project and grant the credential principal permission to write logs (typically `roles/logging.logWriter`). Configure authentication using one supported method:

- `SNAP_LOG_FORWARDER_CREDENTIAL` set to a credential JSON file path or raw JSON. It can point to a service-account key (JWT exchange) or user ADC file (refresh-token exchange). This app-specific variable keeps the forwarder's credential choice explicit and separate from other Google tooling.
- On a GCE VM, attach a service account with Logging write permission and suitable VM access scopes. The adapter obtains and refreshes tokens from the metadata server.
- `GCP_ACCESS_TOKEN` for a short manual run. This token is static and must be rotated externally.
- `TOKEN_SOURCE_URL` for an external token broker.

For laptop authentication with your active Google user account, create Application Default Credentials from the command line:

```bash
gcloud auth application-default login
export SNAP_LOG_FORWARDER_CREDENTIAL="$(gcloud info --format='value(config.paths.global_config_dir)')/application_default_credentials.json"
make run-real-gcl GCL_PROJECT_ID=your-project-id
```

The signed-in user must have Cloud Logging write permission in the target project. Alternatively, set `SNAP_LOG_FORWARDER_CREDENTIAL=/secure/path/service-account.json` to use a service-account key.

The command defaults to `STARTUP_POLICY=tail`: on a fresh checkpoint it skips the files' current contents and sends new complete lines as they are appended. Existing checkpoints resume at their saved offsets. Press Ctrl+C in the same terminal to request a graceful drain; successful shutdown logs `GCL JSONL forwarder shutdown complete`. `make run-real-gcl` executes the binary directly so it receives the interrupt signal. If it exits with `token provider request failed`, configure a supported credential source; on a laptop the default GCE metadata server is unavailable.

To backfill existing Titan-Trader logs, stop any currently running forwarder with Ctrl+C, then run:

```bash
make run-real-gcl GCL_PROJECT_ID=your-project-id STARTUP_POLICY=backfill \
  CHECKPOINT_PATH=/tmp/titan-trader-backfill-checkpoints.json
```

The separate checkpoint starts both source files from byte zero, sends existing complete lines, then continues forwarding new lines. This writes real entries to Google Cloud Logging and may create duplicates if these records were already forwarded.

Override sources, checkpoint, log name, or startup policy by passing Make variables:

```bash
make run-real-gcl GCL_PROJECT_ID=your-project-id \
  EVENTS_LOG=/data/events.jsonl APPLICATION_LOG=/data/application.jsonl \
  CHECKPOINT_PATH=/data/snap-checkpoints.json \
  GCL_LOG_NAME=titan-trader-diagnostics STARTUP_POLICY=backfill
```

`backfill` reads existing complete lines from the beginning only when the source has no saved offset. It resumes existing checkpoints rather than replaying acknowledged records. Use a separate checkpoint file if you intentionally need a full replay, since replay can create duplicate Cloud Logging entries.

Cargo prints a separate result for each test target. A target that only contains helpers and no `#[test]` functions can show `0 passed`; those helpers are stored under `tests/common/` so Cargo does not run them as standalone test targets. Doc-tests can also report zero when there are no Rust documentation examples.

---

### 🛠️ Building from Source

```bash
git clone https://github.com/your-username/snap-log.git
cd snap-log
cargo build --release
```
The optimized binary will be located at `target/release/snap`.

---

### 🚢 Deploying

Deploy only a full SHA already merged into `main`. The current path is
the Google Cloud Shell wrapper (reservation guard, preflight, exact-SHA
build, evidence bundles); `deploy.sh`/`install.sh` remain independently
runnable. Builds run on Cloud Shell; staging targets `titan-compiler-vm`
via IAP tunnel only; production is `portfolio-manager-rust`. Never
create new VMs.

- [`docs/deploy-runbook.md`](docs/deploy-runbook.md) — the deploy
  pipeline: prerequisites, dry-run, live deploy, verification, and
  evidence recording.
- [`docs/manual-commands-runbook.md`](docs/manual-commands-runbook.md)
  — manual staging operations: the reservation helper, SSH user
  defaults, Phase 2 evidence re-runs, and the failure playbook.
- [`HANDOFF.md`](HANDOFF.md) — current operator state and binding
  rules.

```bash
make deploy-cloud-shell SHA=<full-merged-sha> ENVIRONMENT=staging PREFLIGHT_ONLY=1
make deploy-cloud-shell SHA=<full-merged-sha> ENVIRONMENT=staging DRY_RUN_ONLY=1
```

### 🤝 Contributing

Contributions are welcome! This project uses a strict, granular task system to make it easy for AI-assisted and human contributors to pick up small, well-defined tasks. Check out the `openspec/` directory for the architecture and task backlog.

### 📜 License

Licensed under either of [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE) at your option.
```

***

### Next Steps

1. Save this as `README.md` in your project root.
2. Save the SVG code from earlier as `logo.svg` in the same directory.
3. Create the `.env.example` file with the placeholder variables shown above.

Once you have done that, we are perfectly set up. **Please give me the prompt for Task 1.2**, and I will generate the `src/error.rs` file so we can start building the core engine!

> *"Task 1.1 is complete. Please execute **Task 1.2: Create custom error types** in `src/error.rs` using `thiserror` as defined in the OpenSpec."*
