# Tasks: GCL E2E Log Push Simulation

## 1. Configuration (GCL mode)

- [ ] 1.1 Add to `src/config.rs` (all optional; GCL mode activates when `gcl_project_id` is set):
  - `gcl_project_id` (env: `GCL_PROJECT_ID`)
  - `gcl_endpoint` (env: `GCL_ENDPOINT`, default `https://logging.googleapis.com`)
  - `gcl_log_name` (env: `GCL_LOG_NAME`, default `snap-log-forwarder`)
  - `token_source_url` (env: `TOKEN_SOURCE_URL`)
  - `token_ttl_skew_secs` (env: `TOKEN_TTL_SKEW_SECS`, default 60)
  - `gcl_batch_max_entries` (env: `GCL_BATCH_MAX_ENTRIES`, default 100)
  - `gcl_batch_flush_ms` (env: `GCL_BATCH_FLUSH_MS`, default 1000)
- [ ] 1.2 Add `Config::is_gcl_mode()` helper + unit tests for defaults/parsing
- [ ] 1.3 Verify with `cargo check` / `cargo test config`

## 2. Payload Mapping (`src/gcl/payload.rs`)

- [ ] 2.1 Implement `to_log_entries(&Value, &Config) -> Vec<Value>`: object maps to 1 entry; array expands to N entries
- [ ] 2.2 Build entry fields: `logName`, `resource` (`type: "gce_instance"`, labels `project_id`, `instance_id`, `zone`; instance metadata env-overridable for tests via `GCE_INSTANCE_ID`, `GCE_ZONE`), RFC 3339 UTC `timestamp`, `severity: "INFO"`, `jsonPayload` verbatim
- [ ] 2.3 Unit tests: lossless payload, required fields present, array expansion, timestamp format
- [ ] 2.4 Declare `pub mod gcl;` in `src/lib.rs`

## 3. Token Source (`src/gcl/token.rs`)

- [ ] 3.1 Define `#[async_trait] trait TokenSource { async fn token(&mut self) -> Result<String, AppError>; }` with `#[mockall::automock]`
- [ ] 3.2 Implement `HttpTokenSource`: POST `TOKEN_SOURCE_URL`, parse `{access_token, expires_in, token_type}`, cache `(token, expires_at = now + expires_in - skew)`, refresh when expired
- [ ] 3.3 Handle malformed token responses as `AppError::AuthError`; never send bogus tokens
- [ ] 3.4 Unit tests with Wiremock: fetch, cache reuse (1 fetch, 2 sends), proactive refresh after short TTL, malformed response error

## 4. GCL Client (`src/gcl/client.rs`)

- [ ] 4.1 Implement `GclClient::write_entries(&[Value])`: POST `{GCL_ENDPOINT}/v2/entries:write` with body `{"entries":[...]}` and Bearer token from `TokenSource`
- [ ] 4.2 Response policy: 2xx ok; 401 refresh once + retry same batch; second 401 drop with auth error; other 4xx fail fast; 5xx existing exponential backoff (`MAX_RETRIES`)
- [ ] 4.3 Batch accumulator: flush at `gcl_batch_max_entries` or `gcl_batch_flush_ms` timer, whichever first; split oversized input across requests
- [ ] 4.4 Unit tests per status class (Wiremock scenarios for 401-then-200 and persistent 401)

## 5. Sender Integration (`src/sender.rs`)

- [ ] 5.1 Branch on `config.is_gcl_mode()`: GCL path feeds batch accumulator into `GclClient`; legacy `CLOUD_LOG_API_URL` path unchanged
- [ ] 5.2 Ensure graceful shutdown flushes pending batch before exit (bounded by existing shutdown logic)
- [ ] 5.3 Regression: existing `tests/e2e.rs` suite still passes untouched

## 6. Simulated-GCL E2E Suite (`tests/gcl_e2e.rs`)

- [ ] 6.1 Harness helper: single Wiremock server registering `/token` (configurable `expires_in`, sequence of distinct tokens) and `/v2/entries:write` (header validation + scenario chains); spawn binary via existing app-guard pattern with GCL env vars
- [ ] 6.2 `test_gcl_e2e_happy_path` — schema-valid single delivery, 1 token fetch, clean SIGINT shutdown
- [ ] 6.3 `test_gcl_e2e_proactive_refresh` — short TTL elapses between writes; 2 fetches, 2 writes, zero 401s
- [ ] 6.4 `test_gcl_e2e_401_reactive_refresh` — scenario mock 401 then accept; exactly 2 write attempts, batch delivered
- [ ] 6.5 `test_gcl_e2e_persistent_401_bounded` — always 401; at most 1 refresh, batch dropped, process alive
- [ ] 6.6 `test_gcl_e2e_5xx_backoff` — 500, 500, 200; 3 attempts, timing sanity
- [ ] 6.7 `test_gcl_e2e_400_fail_fast` — 400; 1 attempt, dropped
- [ ] 6.8 `test_gcl_e2e_batch_by_size` — 150-element array, max 100 yields requests of 100 + 50, no dupes/loss
- [ ] 6.9 `test_gcl_e2e_batch_by_time` — trickle writes coalesced into fewer requests
- [ ] 6.10 Add `#[ignore]` stub module `real_gcl_seam` documenting Phase 2 gating (`REAL_GCL_TESTS=1`) with TODO references

## 7. Validation & Docs

- [ ] 7.1 `cargo test` full suite green (no network egress)
- [ ] 7.2 Update `README.md` configuration table with GCL env vars + simulation quickstart
- [ ] 7.3 Open follow-up change folder `gcl-real-e2e` placeholder (proposal only) noting IAM prerequisites — or defer with note
- [ ] 7.4 Mark specs satisfied; request archive readiness review
