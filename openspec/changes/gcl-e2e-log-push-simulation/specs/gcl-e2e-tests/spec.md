## Purpose

Defines the Phase 1 end-to-end test suite that simulates Google Cloud Logging locally (Wiremock fake GCL endpoint + fake expirable-token issuer) and verifies the full forwarder pipeline: watch → validate → map → authenticate → batch → send → retry/shutdown.

## ADDED Requirements

### Requirement: Simulated GCL Harness

The E2E suite SHALL start one Wiremock `MockServer` per test acting as both the token issuer (`POST /token`, OAuth2 response shape with configurable short `expires_in`) and the GCL receiver (`POST /v2/entries:write`, validating Authorization headers), and SHALL spawn the compiled `snap-log-forwarder` binary with `GCL_ENDPOINT` and `TOKEN_SOURCE_URL` pointed at the mock base URL. No real cloud credentials may be required.

#### Scenario: Mock server hosts both routes
- **WHEN** a GCL e2e test runs
- **THEN** `/token` and `/v2/entries:write` are registered on the same mock server and the spawned binary targets them via env vars only

### Requirement: Happy Path Delivery Test

The suite SHALL include `test_gcl_e2e_happy_path`: writing a valid JSON log file results in exactly one `entries:write` request whose body passes GCL schema validation (`entries[]` with `logName`, `resource.type`, `resource.labels.project_id`, RFC 3339 `timestamp`, `jsonPayload` equal to source object) and carries a Bearer token previously issued by `/token`.

#### Scenario: Schema-conformant delivery
- **WHEN** the happy path test completes
- **THEN** the mock received 1 `entries:write` with valid schema, 1 token fetch, and the binary exits cleanly on SIGINT

### Requirement: Token Expiry And Refresh Tests

The suite SHALL include tests using a short-TTL fake token:
- `test_gcl_e2e_proactive_refresh`: after TTL+skew elapses, the next batch uses a newly fetched token without any 401 occurring.
- `test_gcl_e2e_401_reactive_refresh`: scenario-chained mock rejects the first token with 401 and accepts the refreshed token; the batch is delivered in exactly two `entries:write` attempts.
- `test_gcl_e2e_persistent_401_bounded`: mock always returns 401; the client performs at most one refresh and drops the batch (no infinite loop).

#### Scenario: Expired token triggers refresh not failure
- **WHEN** the proactive-refresh test lets the cached token expire between two writes
- **THEN** token fetch count is 2, entry-write count is 2, and no 401 was returned by the mock

### Requirement: Retry And Fail-Fast Tests

The suite SHALL include `test_gcl_e2e_5xx_backoff` (500, 500, 200 → 3 attempts, exponential delays) and `test_gcl_e2e_400_fail_fast` (400 → 1 attempt, batch dropped).

#### Scenario: Transient outage recovered
- **WHEN** the mock returns 500 twice then 200
- **THEN** the batch is eventually accepted with backoff ≥ 1s between attempts

### Requirement: Batching Tests

The suite SHALL include `test_gcl_e2e_batch_by_size` (file containing an array of > `GCL_BATCH_MAX_ENTRIES` objects → multiple requests each ≤ max) and `test_gcl_e2e_batch_by_time` (slow trickle of writes → entries coalesced into fewer requests than writes).

#### Scenario: Size split correct
- **WHEN** a 150-element array is written with max entries = 100
- **THEN** requests contain 100 and 50 entries respectively, no entry duplicated or lost

### Requirement: Phase 2 Seam Documented

The suite SHALL define (as skipped/commented scaffolding or `#[ignore]`-tagged stubs) where the real-credentials e2e will attach: identical scenarios run against `https://logging.googleapis.com` gated by `REAL_GCL_TESTS=1`, added by the follow-up change `gcl-real-e2e`.

#### Scenario: Real-mode stub inert in CI
- **WHEN** `cargo test` runs without `REAL_GCL_TESTS=1`
- **THEN** no network traffic leaves the machine and all GCL e2e tests pass against mocks only
