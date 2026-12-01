# Change: Google Cloud Logging E2E Simulation (with expirable token auth)

## Why

We are setting up Google Cloud IAM permissions so `snap-log-forwarder` can push application and system logs directly to Google Cloud Logging (GCL) via the REST API. That permission setup is still in progress, but we cannot block development on it.

Today the forwarder POSTs raw JSON payloads to a generic `CLOUD_LOG_API_URL` with a static bearer key. GCL has a specific wire contract (`POST /v2/entries:write`) and an OAuth2 authentication model based on **short-lived, expirable access tokens** (~1 hour TTL). Before real credentials exist, we need a full end-to-end test that simulates the entire GCL pipeline — endpoint contract, request/response shapes, token issuance, expiry, and refresh — using a local fake (Wiremock) so behavior is verified against the real API shape.

This change defines **Phase 1: simulated GCL e2e**. It explicitly lays groundwork for **Phase 2: real-credentials e2e** (behind a feature flag), which will run once IAM is ready. Phase 2 is a non-goal here.

## What Changes

- **New capability `gcl-payload-mapping`**: Convert validated JSON log lines into GCL `LogEntry` objects (`logName`, `resource.type="gce_instance"`, `timestamp`, `jsonPayload`, `severity`) and batch them into a single `entries:write` request body.
- **New capability `gcl-auth-token`**: Introduce a `TokenSource` abstraction returning an **expirable access token** (default TTL 3600s, simulated by a local fake token generator). The sender attaches `Authorization: Bearer <token>` and proactively refreshes when the token is expired/expiring before sending; a 401 mid-flight also triggers one refresh + retry.
- **New capability `gcl-e2e-tests`**: Full e2e suites (spawned binary + Wiremock fake GCL) covering: happy path, token expiry & refresh, 401 fail-fast vs. refresh, 5xx backoff retry, batching, and payload schema conformance.
- **Config additions**: `GCL_PROJECT_ID`, `GCL_ENDPOINT` (override for tests; defaults to `https://logging.googleapis.com`), `GCL_LOG_NAME`, `TOKEN_SOURCE_URL` (fake token endpoint in simulation; real metadata/OAuth endpoint in Phase 2), `TOKEN_TTL_SKEW_SECS`.
- Existing generic `CLOUD_LOG_API_URL` path remains untouched (non-breaking); GCL mode activates when `GCL_PROJECT_ID` is set.

## Capabilities

### New Capabilities
- `gcl-payload-mapping`: JSON line → GCL LogEntry conversion and `entries:write` batching.
- `gcl-auth-token`: Expirable bearer token acquisition, caching, and refresh semantics.
- `gcl-e2e-tests`: Simulated-GCL end-to-end test scenarios and harness requirements.

### Modified Capabilities
- None (core-functionality retry/shutdown semantics are reused as-is; only the transport target and auth source change).

## Impact

- **Affected code**: `src/config.rs` (new env vars), new `src/gcl/` module (`payload.rs`, `client.rs`, `token.rs`), `src/sender.rs` (token-aware send path), `tests/` (new `gcl_e2e.rs`).
- **Dependencies**: no new heavy deps expected; reuse `reqwest`, `serde_json`, `wiremock`, `tokio`. Possibly `chrono` for timestamp handling (already transitively available or add if needed).
- **APIs**: outbound traffic now conforms to GCL `entries:write`; inbound surface unchanged.
- **Risk**: low — additive; simulation runs entirely locally with no cloud credentials required.
- **Follow-up (out of scope)**: Phase 2 real-credentials e2e gated by `#[ignore]` / `--ignored` and a `REAL_GCL_TESTS=1` env check, plus ADC/IAM workbook.
