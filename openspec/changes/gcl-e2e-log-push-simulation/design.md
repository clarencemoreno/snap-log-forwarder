# Design: GCL E2E Log Push Simulation

## Context

The forwarder currently ships validated JSON to a generic HTTP endpoint with a static bearer key (`src/sender.rs`). Google Cloud Logging requires:

1. `POST {endpoint}/v2/entries:write` with body `{ "entries": [LogEntry, ...] }`.
2. OAuth2 bearer access tokens that **expire** (Google-issued tokens have ~1h TTL). Our simulation must model exactly this: an expirable, generated token — not long-running.
3. Monitored resource (`gce_instance` in production; `global` fallback acceptable in tests) and RFC 3339 timestamps.

IAM setup is pending, so Phase 1 simulates the entire GCL surface locally with Wiremock: one mock server plays both the fake token issuer (short-TTL JWT-like opaque tokens) and the fake `entries:write` receiver. Phase 2 (real credentials) swaps only the `TokenSource` implementation and default endpoints — no test-harness changes.

## Goals / Non-Goals

**Goals:**
- Faithful emulation of the GCL `entries:write` REST contract in e2e tests.
- Expirable-token lifecycle fully exercised: issuance → cached use → expiry detection → refresh → re-use; plus server-side 401-on-expired behavior.
- Preserve existing retry/backoff/fail-fast semantics from `core-functionality`.
- Zero cloud dependency for Phase 1 CI runs.

**Non-Goals:**
- Real GCP calls, ADC discovery, service-account JSON parsing (Phase 2).
- `logs.write` quota handling / partial-success (`WriteLogEntriesResponse` per-entry errors) beyond shape validation.
- Changing the generic `CLOUD_LOG_API_URL` mode.

## Decisions

### D1: Single Wiremock server fakes both GCL and the token issuer

**Decision:** One `MockServer` registers routes:
- `POST /token` → returns `{"access_token": "...", "expires_in": <ttl>, "token_type": "Bearer"}` (OAuth2 shape).
- `POST /v2/entries:write` → validates `Authorization` header against currently-valid fake tokens; returns 200 `{"entries":[...]}` echo, or 401 for expired/unknown tokens, or scripted 5xx/4xx.

**Why:** Matches how real deployment hits two hosts (`oauth2.googleapis.com` / metadata + `logging.googleapis.com`) while keeping one base URL override simple in config (`GCL_ENDPOINT`, `TOKEN_SOURCE_URL`). Wiremock supports stateful scenario chains (`Given/When/Then` scenarios) which we use to flip token validity over time without sleeps tied to wall-clock expiry.

**Alternatives considered:**
- Two separate mock servers — more realistic but doubles port plumbing for no behavioral gain. Rejected.
- Real short JWTs with signature verification — unnecessary; GCL accepts opaque tokens; expiry logic lives client-side + 401 path. Rejected for complexity.

### D2: Token TTL is configurable and *short* in tests; client uses skew-based proactive refresh

**Decision:** `TokenSource` caches `(access_token, expires_at = now + expires_in - skew)`. `TOKEN_TTL_SKEW_SECS` default 60. In e2e tests the fake issuer returns `expires_in: 2` (seconds) so expiry is exercised quickly; production default remains ~3600s from Google's response. Refresh is triggered when `now >= expires_at` before sending, and once on a 401 response.

**Why:** The requirement is an expirable, generated, non-long-running token (~1h). Proactive refresh avoids thundering-herd 401s; single reactive refresh bounds worst-case latency. Skew prevents boundary races.

**Alternatives considered:**
- Refresh only on 401 — simpler but every expiry costs a failed request; rejected.
- Background timer task refreshing ahead of time — extra task lifecycle complexity for a single-token workload; rejected as YAGNI.

### D3: Payload mapping — each watched-file JSON object becomes one LogEntry

**Decision:** On a validated file event, the processor emits entries mapped as:
```json
{
  "logName": "projects/{project_id}/logs/{GCL_LOG_NAME}",
  "resource": {"type": "gce_instance", "labels": {"instance_id": ..., "zone": ..., "project_id": ...}},
  "timestamp": "<RFC3339 UTC, read-time>",
  "severity": "INFO",
  "jsonPayload": { ...original object... }
}
```
Batching: entries accumulated up to `GCL_BATCH_MAX_ENTRIES` (default 100) or `GCL_BATCH_FLUSH_MS` (default 1000), whichever first, then sent as one `entries:write`. If the watched file contains a top-level JSON array, each element maps to one entry (naturally exercises batching).

**Why:** Mirrors Ops Agent conventions; keeps original payload intact under `jsonPayload` (lossless); array support lets a single write produce multiple entries to prove batching in e2e.

**Alternatives considered:**
- Whole file as a single `jsonPayload` (current behavior) — loses per-line granularity and batch testing surface. Rejected for GCL mode only.
- `textPayload` fallback for non-JSON lines — out of scope; invalid JSON stays dropped per core spec.

### D4: Module layout & DI seam

**Decision:** New `src/gcl/` module:
- `payload.rs` — pure functions `to_log_entries(&Value, &GclConfig) -> Vec<Value>` (unit-testable, no I/O).
- `token.rs` — `#[async_trait] trait TokenSource { async fn token(&mut self) -> Result<String> }` with `MockTokenSource` (automock) and `HttpTokenSource` (POSTs to `TOKEN_SOURCE_URL`, parses `expires_in`).
- `client.rs` — `GclClient { http, cfg, tokens }` implementing `write_entries(batch)` with the retry policy delegated to existing backoff logic; 401 → refresh once → retry; 4xx (non-401) → fail fast; 5xx → backoff.

`sender.rs` selects `GclClient` when `GCL_PROJECT_ID` is set, else legacy path.

**Why:** Keeps the proven retry loop untouched; auth concerns isolated behind one trait so Phase 2 replaces only `HttpTokenSource` (with ADC/metadata) without touching client or tests.

### D5: E2E harness extends existing binary-spawn pattern

**Decision:** Reuse the established pattern (`tests/e2e.rs`, app guard): spawn compiled binary with env pointing `GCL_ENDPOINT` and `TOKEN_SOURCE_URL` at the Wiremock base URL. New file `tests/gcl_e2e.rs`. Assertions via `MockServer::received_requests()` parsed as JSON, checking schema fields, entry counts, and Authorization header equality across phases. Scenario-chained mocks simulate: token valid → expired (401) → refreshed token accepted.

**Why:** Tests the real process incl. config parsing and shutdown; consistent with repo convention.

## Risks / Trade-offs

- **Timing flakiness with 2s TTL tokens** → mitigated by scenario-based (not clock-based) server-side validity plus generous assertion timeouts; client skew makes proactive refresh deterministic.
- **Wiremock scenario state leaking between tests** → each test starts its own `MockServer` instance (fresh state).
- **Schema drift vs. real GCL** → payload fixtures copied from GCL v2 docs into unit tests; Phase 2 real-credentials run is the ultimate check (documented follow-up).
- **Backpressure**: bounded channel sizes unchanged; large batches could block sender — capped by `GCL_BATCH_MAX_ENTRIES`.

## Migration / Rollout

1. Land specs + tasks (this change).
2. Implement modules with unit tests; legacy mode unaffected.
3. Add `tests/gcl_e2e.rs`; wire into CI (no secrets needed).
4. After IAM ready: open follow-up change `gcl-real-e2e` (Phase 2) gated by `REAL_GCL_TESTS=1` + `#[ignore]`.
