# Tasks: Typed Error Classification, Sink Outcomes, and Per-Source Isolation

## 0. Resolve Design Decisions

- [ ] 0.1 Decide `ForwarderError` variant shape (fatal vs retryable-with-delay vs source-scoped) and whether `src/error.rs` `AppError` is replaced, folded in, or left for the legacy pipeline.
- [ ] 0.2 Decide `Retry-After` handling: header units (seconds vs HTTP-date), maximum backoff cap. Exhaustion policy is fixed by the existing contract: on exhausted bounded retries, report failure, exit non-zero, and leave offsets unchanged for replay on restart; decide only whether to additionally warn/park before exiting.
- [ ] 0.3 Decide exit-code contract: which error classes exit 1 vs 2, documented for deploy tooling.

## 1. Typed Errors

- [ ] 1.1 Define `ForwarderError` enum with fatal and retryable variants carrying enough context (source path, status, retry delay) for logging and exit mapping.
- [ ] 1.2 Replace `type Result<T> = Result<T, String>` in `src/gcl.rs` and `src/gcl/auth.rs` with the typed result; sanitize messages so no credential material can appear in error strings.
- [ ] 1.3 Map error classes to process exit in `src/main.rs` per decision 0.3. Retryable errors never terminate the run loop during backoff; retry exhaustion follows the documented policy from 0.2 (report failure, offsets unchanged, non-zero exit).

## 2. Sink Outcomes and Adapter Trait (closes OpenSpec 1.3 / 1.4 of gcl-e2e-log-push-simulation)

- [ ] 2.1 Define per-record `SinkOutcome` (`Accepted`, `Retryable { after }`, `Permanent`) reported per record within batch results, and wire it through delivery so each source's checkpoint advances only through its longest contiguous accepted prefix; rejected records remain recoverable.
- [ ] 2.2 Define the provider-neutral sink adapter trait: batch delivery, provider limit reporting, authentication, and response/error classification.
- [ ] 2.3 Refactor the GCL adapter into the first trait implementation without changing wire format, auth flows, or checkpoint behavior.
- [ ] 2.4 Implement the HTTP status classification table: 429/408 retryable honoring `Retry-After` (bounded per 0.2); 5xx/timeouts keep bounded retry; 400/401/403/404 fail fast; 401 refreshes once.

## 3. Per-Source Failure Isolation

- [ ] 3.1 Scope reader errors to their source: log with source path, skip that source, resume on the next poll tick; never propagate a single-source read failure to the run loop.
- [ ] 3.2 Reserve fatal termination for systemic failures only: invalid configuration, checkpoint write failure, unrecoverable auth rejection.
- [ ] 3.3 Emit a warning (rate-limited if repeated) when a source is skipped, so silent data gaps are visible.

## 4. Tests

- [ ] 4.1 Wiremock test: 429 with `Retry-After` retries the same batch and checkpoints only after acceptance (twin of the 5xx retry test).
- [ ] 4.2 Wiremock test: 408 retries; 400/403/404 fail fast with distinct exit behavior.
- [ ] 4.3 Isolation test: one source made unreadable does not stop delivery from the other source; skipped source resumes when readable again.
- [ ] 4.4 Unit tests for the status classification table and `Retry-After` parsing (seconds and HTTP-date forms).
- [ ] 4.5 Partial-acceptance test: a mixed-source batch with rejected records leaves those records recoverable (replayed on restart) while other sources' records continue to be delivered and checkpointed.
- [ ] 4.6 Regression: full suite passes with no changes to existing test expectations (`cargo test -- --test-threads=1`).
- [ ] 4.7 Add a GitHub Actions CI workflow running `cargo test -- --test-threads=1` and `openspec validate --strict` on pull requests, so PRs carry automated evidence.

## 5. Documentation and Task Reconciliation

- [ ] 5.1 Mark OpenSpec tasks 1.3 and 1.4 of `gcl-e2e-log-push-simulation` complete with evidence once 2.1–2.4 land.
- [ ] 5.2 Document the exit-code contract and the retryable-vs-fatal policy in the README.
- [ ] 5.3 Record test evidence (suite results) in this file without claiming live cloud delivery.
