# Change: Provider-Neutral JSONL Log Forwarding with GCL Simulation

## Why

`snap-log-forwarder` is an open-source companion to Titan-Trader, but it must remain useful as a general-purpose log forwarder. It should efficiently deliver records from configured local JSONL files without depending on which application produced or published them. Google Cloud Logging is the first target; the architecture should allow AWS or another sink to be added without changing file ingestion.

The current application watches one path, parses the entire file as one JSON value, and posts it to a generic endpoint with a static bearer key. That does not fit append-only JSONL diagnostics such as Titan-Trader's `events.jsonl` and `application.jsonl`, and it does not implement GCL's `entries:write` contract. IAM setup is still in progress, so the GCL adapter needs a local Wiremock simulation. Production credentials are supplied through environment variables and interpreted by the selected provider adapter.

## What Changes

- Add a provider-neutral ingestion core that tails multiple configured JSONL files incrementally, preserving each source record and its source identity.
- Define per-file checkpointing and recovery semantics, including startup backfill, partial lines, malformed records, truncation, rotation, retries, process restart, and acknowledgment before checkpoint advancement.
- Add a sink adapter boundary for provider-specific payload mapping, authentication/signing, batching limits, and response/error classification.
- Implement Google Cloud Logging first: map records to `LogEntry`, preserve source timestamps when present, batch `entries:write`, and simulate token acquisition/expiry/401 refresh with Wiremock.
- Read credentials from environment variables behind provider-specific auth adapters. GCP supports `GCP_ACCESS_TOKEN`, `TOKEN_SOURCE_URL`, service-account JWT exchange via `GOOGLE_APPLICATION_CREDENTIALS`, and GCE metadata-server tokens. AWS mode uses standard `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optional `AWS_SESSION_TOKEN`, and `AWS_REGION` environment variables and signs requests with AWS SigV4. Never log credential values.
- Use a bodyless `GET` with `Metadata-Flavor: Google` for GCE metadata token requests; preserve POST for OAuth exchanges and configured token brokers.
- Keep the legacy generic endpoint mode compatible where practical. Provider selection is explicit and validated; GCL is not inferred only from an unrelated optional project ID.
- Refresh renewable GCP credentials in the adapter; static environment tokens remain externally rotated. Simulation tokens do not establish production cloud authentication.

## Capabilities

### New Capabilities
- `jsonl-ingestion`: Incremental tailing of multiple JSONL sources with durable per-source delivery checkpoints and recovery behavior.
- `provider-neutral-sinks`: Stable record/batch delivery interface and provider-specific auth, mapping, limits, and failure outcomes.
- `gcl-payload-mapping`: Mapping source records to GCL `LogEntry` objects and `entries:write` batches.
- `gcl-auth-token`: GCL bearer token acquisition from environment configuration, expiry/refresh behavior, and a simulated token source for tests.
- `gcl-e2e-tests`: Local end-to-end tests for ingestion through the simulated GCL adapter.

### Modified Capabilities
- `core-functionality`: Multiple input files, incremental JSONL semantics, delivery acknowledgment/checkpointing, and bounded shutdown flush.

## Impact

- **Affected code**: `src/config.rs`, `src/watcher.rs` or a new tailing module, `src/processor.rs`, `src/sender.rs`, a provider-neutral sink interface, `src/gcl/`, and tests.
- **Credentials**: GCP bearer token and AWS credential environment variables are consumed only by their provider adapters. Secrets are not persisted in checkpoints or emitted in logs. AWS uses SigV4, not a bearer token.
- **Testing**: Phase 1 uses Wiremock only and requires no real cloud credentials. A separate opt-in live smoke test with real ADC/IAM or AWS credentials is required before production rollout.
- **Non-goal**: This change does not implement every cloud provider. It establishes and validates the seam with GCL first; AWS adapter work may be a subsequent change if not included in this implementation.

## Open Design Decisions To Resolve Before Implementation

1. Choose provider selection/config shape (`SINK_PROVIDER` and provider-specific settings) and make invalid/missing credentials fail clearly at startup.
2. Set startup behavior for existing file contents: backfill all complete records or start at EOF. Make it configurable if both use cases matter.
3. Define checkpoint location, atomic persistence, and the at-least-once delivery contract. Checkpoints advance only after sink acknowledgment; stable record IDs/deduplication metadata should make replay observable and safe where supported. For crash-safe rotation, decide whether rotated files are retained until acknowledged or whether unread generations are spooled durably; an unlinked old file handle cannot be recovered after process exit.
4. Define malformed-record policy (skip with durable diagnostic or pause source) and maximum line size.
5. Select GCL monitored-resource configuration based on deployment host; do not assume `gce_instance` on every host.
6. Define how GCP access tokens are refreshed when supplied as environment variables (external rotation/restart or a replaceable token-source interface).

## Phase Boundary

Phase 1 validates JSONL ingestion and the GCL adapter against local mocks. It does not prove live cloud authentication or delivery. Before production use, perform a separately authorized, opt-in smoke test using real provider credentials and verify received entries. AWS or other sink adapters should be addable without changes to the tailing/checkpoint core.
