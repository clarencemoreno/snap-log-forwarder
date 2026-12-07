# Change: Typed Error Classification, Sink Outcomes, and Per-Source Isolation

## Why

The GCL forwarding path currently uses `type Result<T> = std::result::Result<T, String>` (`src/gcl.rs`, `src/gcl/auth.rs`). A string error cannot distinguish *fatal* conditions (bad configuration, corrupt checkpoint) from *retryable* ones (rate limiting, transient upstream failures). This single design choice is the root cause of three related defects found in code review:

1. **HTTP 4xx classification is too blunt.** In `send_batch`, every 4xx except 401 is treated as a permanent failure and propagates as a fatal error that exits the process. HTTP 429 (rate limited) and 408 (request timeout) are retryable by definition; a rate-limited source therefore crash-loops under a service manager instead of backing off and honoring `Retry-After`. (Review finding #2)
2. **One bad source kills the whole forwarder.** Any error from reading one configured source propagates through the run loop and terminates the process, so an unreadable, permission-denied, or transiently failing file stops delivery for every other source. (Review finding #1)
3. **The defined error types are never used.** `src/error.rs` declares a `thiserror`-based `AppError` that no module on the GCL path references, and no `accepted` / `retryable` / `permanent` outcome types exist, so OpenSpec tasks 1.3 and 1.4 cannot be completed.

Completing this work package unblocks OpenSpec tasks 1.3 (outcome types) and 1.4 (sink adapter trait) of `gcl-e2e-log-push-simulation`, and establishes the seam the AWS adapter (task 5.2) will require.

## What Changes

- **Typed errors**: Replace `Result<T, String>` on the GCL path with a `ForwarderError` enum distinguishing `Fatal` (exit non-zero, no retry), `Retryable { after: Duration }` (back off and retry), and source-scoped failures. Retryable errors never terminate the run loop *during backoff*.
- **Retry-exhaustion semantics (by failure scope)**:
  - *Source-scoped exhaustion* — when the retry budget for records from one source is exhausted (that source's records repeatedly fail while the sink itself is healthy), the offending batch is parked and **backpressure is applied to that source only**: reading pauses for it until its parked batch drains, with capped exponential backoff and rate-limited warnings. Records from other sources keep flowing, and checkpoints advance only through accepted prefixes, so parked records replay on restart.
  - *Sink-wide exhaustion* — when failures indicate the sink itself is unavailable (auth rejection, endpoint down, checkpoint write failure), the documented policy applies: report the failure, exit non-zero, and leave offsets unchanged for replay on restart (matching the bounded-retry scenario of `gcl-e2e-log-push-simulation`).
- **Sink outcomes (task 1.3)**: Define per-record `SinkOutcome` with `Accepted`, `Retryable { after }`, and `Permanent` variants, reported per record within each batch result so providers with partial acceptance are representable. The core advances each source's checkpoint only through its longest contiguous accepted prefix; rejected records are re-read on restart (at-least-once), and records from other sources in the same batch continue to be delivered independently.
- **Sink adapter trait (task 1.4)**: Define a provider-neutral trait for batch delivery, provider limit reporting, authentication, and response classification. The GCL adapter becomes the first implementation; the trait is the seam for future providers.
- **HTTP status classification table**: 429 and 408 become retryable, honoring `Retry-After` when present and bounded by a maximum backoff; 5xx and network timeouts keep the existing bounded retry; 400/401/403/404 remain fail-fast; 401 keeps the existing refresh-once behavior.
- **Per-source failure isolation**: Errors originating from reading one source are logged with the source path, that source is skipped, and reading resumes on the next poll tick. Only systemic failures (checkpoint write failure, invalid configuration) terminate the process.- **Exit-code contract**: Document which conditions exit 0/1/2, so deploy tooling can distinguish "bad config" from "upstream unavailable".

## Capabilities

### Modified Capabilities
- `provider-neutral-sinks`: Explicit typed outcomes (`accepted` / `retryable` / `permanent`) replace string errors at the sink boundary; adapters own status classification including retryable 429/408 with `Retry-After`.
- `jsonl-ingestion`: Per-source failure isolation; a failing source no longer terminates delivery for other sources.

## Impact

- **Affected code**: `src/gcl.rs` (run loop, `send_batch`, `collect_new_lines` error paths), `src/gcl/auth.rs`, `src/main.rs` (exit mapping), `src/error.rs` (replaced or folded into the new enum), plus a new sink trait module.
- **No changes to**: checkpoint file format, JSONL wire payload, GCL request/response format, configuration environment variables, or authentication flows.
- **Testing**: New wiremock test for 429 retry (twin of the existing 5xx retry test); per-source isolation test (unreadable source does not stop others); partial-acceptance test (rejected records in a mixed batch stay recoverable while other sources continue); **mixed-source retry-exhaustion test (one source's records exhaust retries while healthy sources keep forwarding)**; classification-table unit tests. The existing 43 tests must keep passing unchanged.
- **CI**: Add a GitHub Actions workflow running `cargo test -- --test-threads=1` and `openspec validate` on pull requests so every PR carries automated evidence.
- **Non-goal**: This change does not implement the AWS adapter, does not change retry budgets beyond adding 429/408 to the retryable set, and does not restructure the module tree (tracked separately).
