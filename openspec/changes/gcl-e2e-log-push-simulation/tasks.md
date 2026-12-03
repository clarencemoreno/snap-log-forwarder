# Tasks: Provider-Neutral JSONL Forwarding with GCL Simulation

## 0. Resolve Design Decisions

- [x] 0.1 Choose config shape for multiple source paths and `SINK_PROVIDER` selection; define required/optional values per provider.
- [x] 0.2 Decide startup backfill default (`backfill` or `tail`), checkpoint location/format, maximum line size, poison-record policy, and permanent-rejection handling.
- [x] 0.3 Specify portable rotation/truncation behavior and stable record ID format; document at-least-once semantics. Live rotation is handled, but crash recovery for an unlinked old generation still needs retained files or a durable spool.
- [x] 0.4 Decide GCP environment-token refresh/rotation behavior and GCL monitored-resource configuration for supported deployment hosts.

## 1. Provider-Neutral Configuration and Contracts

- [ ] 1.1 Add config for multiple JSONL sources, checkpoint storage, startup policy, batch entry/byte/time limits, provider selection, and provider-specific settings.
- [ ] 1.2 Add GCP environment credential config (`GCP_ACCESS_TOKEN`) and AWS standard credential/region env config; sanitize all credential errors.
- [ ] 1.3 Define source record, stable record ID, per-source checkpoint, and sink outcome types (`accepted`, `retryable`, `permanent`).
- [ ] 1.4 Define sink adapter trait for batch delivery, provider limit reporting, and provider-specific auth/error classification.
- [x] 1.5 Validate config at startup and reject ambiguous provider selection or missing required settings.

## 2. Multi-Source JSONL Ingestion

- [x] 2.1 Implement independent incremental readers for each configured path; emit complete newline-terminated JSON records only.
- [x] 2.2 Preserve source path/identity, byte offsets, original JSON payload, and source timestamp metadata.
- [x] 2.3 Implement partial-line buffering, max line size, malformed-record policy, truncation detection, and live file replacement/rotation handling.
- [x] 2.4 Implement configurable startup backfill/tail behavior.
- [x] 2.5 Persist per-source checkpoints atomically; advance only after sink acceptance; never persist secrets.
- [x] 2.6 Add unit tests for multi-file interleaving, partial lines, invalid then valid lines, restart, truncation, and rotation.

## 3. Batching and Delivery Lifecycle

- [x] 3.1 Batch across sources up to configured entry count, serialized byte size, or flush interval, whichever occurs first.
- [ ] 3.2 Preserve record-to-source checkpoint associations across split batches and partial/permanent outcomes. Split-batch checkpoints are implemented; provider partial-success responses are not.
- [x] 3.3 Retry retryable outcomes with bounded backoff; keep unacknowledged records recoverable.
- [x] 3.4 Implement shutdown drain/flush with a documented timeout and preserve checkpoints for pending/unaccepted records.
- [ ] 3.5 Add fake-sink tests for acknowledgment, retry, permanent failure policy, batch limits, and shutdown.

## 4. Google Cloud Logging Adapter

- [x] 4.1 Add GCL config: project, endpoint, log name/source mapping, resource type/labels, batch limits, and optional source-label mapping.
- [x] 4.2 Map each source record to a GCL LogEntry; preserve payload, valid `timestamp_utc`, source identity, and stable record ID where supported; use documented fallbacks.
- [x] 4.3 Implement `POST /v2/entries:write` with `{ "entries": [...] }` and provider-appropriate request limits.
- [x] 4.4 Implement the GCP authentication adapter for static tokens, token brokers, service-account JWT exchange, and GCE metadata tokens; refresh renewable credentials and document static-token rotation.
- [x] 4.5 Invalidate and refresh once on 401; retry bounded 5xx/timeouts; fail fast on other 4xx.
- [ ] 4.6 Add unit tests for mapping, timestamp preservation, host/resource configuration, token redaction, and response classification. Mapping, timestamps, and status behavior are covered; dedicated token-redaction and resource validation tests remain.
- [x] 4.7 Use a bodyless GCE metadata `GET` with `Metadata-Flavor: Google`; preserve OAuth/token-broker POSTs. Regression coverage verifies method, header, bearer-token propagation, and response-body redaction. Full locked Rust suite passed on 2026-12-03.

## 5. AWS Adapter Seam

- [x] 5.1 Document adapter requirements for AWS authentication, endpoint/payload mapping, limits, and outcomes.
- [ ] 5.2 If AWS is included in this change, implement the selected AWS logging service adapter using standard environment credentials and SigV4; otherwise open a follow-up OpenSpec change.
- [ ] 5.3 Add deterministic tests proving AWS credentials are not treated as bearer tokens and are never logged/persisted.
- [ ] 5.4 Verify provider selection does not alter the JSONL reader or checkpoint model.

## 6. Simulated GCL E2E Suite

- [x] 6.1 Build a per-test Wiremock harness for `/token` and `/v2/entries:write`; use fake short-lived tokens with skew strictly less than TTL.
- [x] 6.2 Spawn the binary with two JSONL sources and test interleaved appends and source attribution.
- [x] 6.3 Test GCL schema, original payload, source timestamp, resource config, token caching, proactive refresh, 401 refresh-once, 400 fail-fast, and 5xx retry.
- [x] 6.4 Test count/byte/time batching, partial final line, malformed record followed by valid record, and shutdown flush.
- [ ] 6.5 Test restart/checkpoint recovery, replacement/rotation, truncation, and at-least-once replay window with a fake sink. Process-level replacement is covered; crash recovery for unlinked generations remains open.
- [x] 6.6 Assert normal tests make no external requests and do not require provider credentials.

## 7. Documentation and Live Validation Gate

- [x] 7.1 Update README with general-purpose purpose, multi-source JSONL behavior, checkpoint guarantees, provider selection, and GCP/AWS env variables.
- [x] 7.2 Document credential rotation, secret redaction, GCP token expiry, AWS SigV4, and that AWS is a follow-up if not implemented here.
- [ ] 7.3 Document an explicit opt-in real-provider smoke test and its required permissions; keep it out of default tests.
- [x] 7.4 Run offline test suite and OpenSpec validation; record results without claiming live cloud delivery. `cargo test -- --test-threads=1` passed; `openspec validate gcl-e2e-log-push-simulation --type change --strict --no-interactive` passed.
- [x] 7.5 Perform a harmless GCE metadata-authenticated live smoke test with two synthetic JSONL sources and a separate log name; verify both entries in Cloud Logging. Readback returned both source markers; the smoke log is excluded from Titan-Core training.
- [x] 7.6 Install the forwarder as a persistent unprivileged systemd service on `portfolio-manager-rust`, using metadata authentication, `tail` startup, persistent checkpoints, and the canonical diagnostics paths. Service is enabled and active; it waits for the Trader runtime to create the source files. The compiler VM remains without Logging write permission.
