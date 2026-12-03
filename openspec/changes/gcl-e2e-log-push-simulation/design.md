# Design: Provider-Neutral JSONL Forwarding and GCL Simulation

## Context

This open-source forwarder complements Titan-Trader but is not tied to Titan-Trader or to any particular log publisher. The intended inputs include `events.jsonl` and `application.jsonl` under the daily runtime diagnostics directory. Both are append-only JSON Lines streams; records can vary by schema version and carry their own `timestamp_utc`.

The current implementation watches one file, reads the entire file, parses it as one JSON value, and posts that value with a static bearer key. It therefore cannot correctly ingest an accumulating JSONL stream, track progress across two files, or deliver provider-specific GCL requests. The change separates source ingestion from sink behavior and uses GCL as the first concrete adapter.

## Goals

- Incrementally tail multiple JSONL files, parse complete records independently, and preserve source identity, payload, and source timestamp.
- Define replay-safe per-file checkpoints and explicit delivery outcomes.
- Batch efficiently while respecting provider entry, byte, and time limits.
- Implement a provider adapter boundary so GCL can be replaced or supplemented by AWS and other sinks without changing ingestion.
- Simulate GCL requests and expiring tokens locally with Wiremock; no live credentials or cloud calls in the normal test suite.
- Consume credentials from environment variables without logging or persisting secrets.

## Non-Goals

- Supporting every cloud provider in this change.
- Exactly-once delivery across process crashes; the checkpoint model provides at-least-once delivery.
- Inferring a monitored resource identity for every possible host without configuration.
- Treating a mock test as proof of live cloud access.

## Decisions

### D1: Multiple incremental JSONL sources

Configuration accepts multiple source paths, including the two Titan-Trader diagnostics files. Each source has independent identity, read offset, partial-line buffer, and checkpoint. The reader emits only complete newline-terminated records; incomplete trailing bytes remain buffered until the next append. Each complete line is parsed independently, so schema variation across records is allowed.

Startup behavior must be explicit: `backfill` begins from the start of existing files; `tail` begins at EOF. The default is chosen and documented before implementation. Detect file identity changes, truncation, and rotation. On rotation, finish readable complete records from the old file when possible and continue from the replacement; never silently reuse an offset against a different file. Enforce a configurable maximum line size.

Malformed JSON must not block all later records. Record a sanitized diagnostic with source and line/offset; advance past malformed lines only according to the documented poison-record policy. Do not log full sensitive payloads by default.

### D2: Acknowledged, at-least-once checkpoints

Persist a checkpoint per source atomically. The checkpoint records source identity and the byte offset through the last record acknowledged by the sink. Advance only after the sink reports acceptance. On crash between remote acceptance and checkpoint persistence, replay is possible; use a stable record identifier derived from source identity plus byte offset (and pass it as labels/metadata where supported). Do not claim exactly-once semantics.

Sink outcomes distinguish accepted, retryable, and permanently rejected records/batches. Retryable batches retain their checkpoint position and use bounded backoff. Permanent rejection follows an explicit policy (durable dead-letter/diagnostic or operator-visible pause); it must not silently advance the checkpoint.

The live process retains and drains an old file handle when it detects path replacement. A crash after rotation can still lose an unread generation if the writer unlinks the renamed file and it is no longer discoverable at restart. Production rotation safety therefore requires either retaining rotated files until acknowledged or adding a durable spool/discoverable-generation index; current checkpoints alone cannot recover an unlinked inode.

### D3: Provider-neutral sink interface

The core passes source records and metadata to a sink adapter. The adapter owns provider mapping, authentication/signing, request limits, and response classification. The core owns tailing, checkpoints, source identity, batching orchestration, retry scheduling, and shutdown drain. Batch flush considers maximum entries, serialized bytes, and elapsed time.

Provider selection is explicit (for example `SINK_PROVIDER=gcp|aws|http`) and validates required settings at startup. AWS support uses SigV4 and standard AWS environment credentials (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optional `AWS_SESSION_TOKEN`, `AWS_REGION`). It is not represented as a bearer-token provider. GCP uses a bearer access token from `GCP_ACCESS_TOKEN` or an interchangeable token source. Environment-only tokens need an explicit refresh/rotation strategy because process environment values do not refresh themselves.

### D4: GCL mapping and resource configuration

GCL sends `POST {GCL_ENDPOINT}/v2/entries:write` with `{ "entries": [...] }`. Each source record is preserved under `jsonPayload`; source `timestamp_utc` is used as `timestamp` when valid, otherwise a documented ingestion-time fallback is used. Carry a configurable source label/log name so records from the two files remain distinguishable. Preserve stable record ID as a label/insert identifier where valid and supported.

Set `logName`, severity (use a recognized record severity when mapped, otherwise `INFO`), and monitored resource. Resource type and labels are configurable or selected by a host-aware detector; `gce_instance` must not be assumed on arbitrary hosts. Tests may use `global`.

### D5: Environment credentials and token lifecycle

Provider adapters read only their documented environment variables. No credential value is included in tracing, error text, checkpoints, or test snapshots. GCP authentication is isolated behind `src/gcl/auth.rs`. Credential selection is deterministic: static `GCP_ACCESS_TOKEN`, then `SNAP_LOG_FORWARDER_CREDENTIAL` (with `GOOGLE_APPLICATION_CREDENTIALS` as a compatibility alias), then `TOKEN_SOURCE_URL`, then GCE metadata (overridable with `GCE_METADATA_TOKEN_URL` for controlled tests). The credential file supports service-account JSON and authorized-user ADC JSON. Service-account auth signs an RS256 JWT for the Logging write scope; authorized-user ADC exchanges its refresh token. GCE auth sends a bodyless `GET` to the metadata token endpoint with the required `Metadata-Flavor: Google` header. Renewable providers cache tokens only until skew-adjusted expiry. Simulation uses a local fake issuer and must remain independent of cloud credentials.

Cache tokens only until their skew-adjusted expiry. Ensure test skew is less than the fake token TTL. On GCL 401, invalidate the cached token, refresh once, and retry the same batch once; a second 401 is permanent auth failure. Other 4xx fail fast; 5xx/timeouts are retryable under bounded backoff. AWS signing uses the current environment credentials and applies AWS-specific error classification.

### D6: Local GCL simulation

Use a per-test Wiremock server for `/token` and `/v2/entries:write`. No cloud credentials are needed. Exercise mapped fields, source timestamps/identity, token caching and refresh, 401 recovery, 4xx fail-fast, 5xx retry, and batch size/byte/time constraints. E2E tests spawn the actual binary and exercise multiple files, interleaved appends, restart/checkpoint recovery, rotation/truncation, partial final lines, malformed records, and graceful shutdown flush.

### D7: Live provider validation is separate

The default test suite is offline. Before production rollout, run an explicitly enabled smoke test against the selected provider using real credentials from environment/credential chain. Verify a harmless test log in the intended project/account and confirm auth, resource mapping, quotas, and observed delivery. GCL mock tests do not complete this gate.

## Risks and Trade-offs

- At-least-once delivery can duplicate a record after remote acceptance but before checkpoint persistence; stable IDs improve deduplication/traceability but do not guarantee provider deduplication.
- Rotation behavior varies by OS and writer; tests must cover replacement and truncation, and implementation must not assume inode semantics are identical on all platforms.
- Holding large records or a slow sink can grow memory; cap line size, batch bytes, channel capacity, and retry retention.
- Static `GCP_ACCESS_TOKEN` values can expire without automatic refresh; renewable token providers refresh automatically and the operator must grant them the required Logging permissions.
- Provider SDK behavior and authentication requirements differ; keep them inside adapters and test their contracts independently.

## Migration

1. Finalize the open design decisions in the proposal.
2. Implement multi-source JSONL reading and checkpoint semantics with fake-sink tests.
3. Add the sink contract and GCL adapter, retaining the legacy HTTP mode if compatibility is required.
4. Add GCL Wiremock e2e coverage and document GCP/AWS environment variables.
5. Run offline tests; then perform a separately authorized live smoke test before production use.
