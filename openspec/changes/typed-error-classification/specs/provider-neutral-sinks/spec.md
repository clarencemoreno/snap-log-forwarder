## ADDED Requirements

### Requirement: Typed Sink Outcomes

The sink boundary SHALL report `accepted`, `retryable` (with a retry delay), and `permanent` outcomes as typed values instead of string errors. The core SHALL advance per-source checkpoints only for accepted batches.

#### Scenario: Retryable outcome preserves checkpoint
- **WHEN** a sink returns a retryable outcome for a batch
- **THEN** the batch is retried after the reported delay and source offsets remain unchanged until acceptance

#### Scenario: Permanent outcome is reported, not fatal to other sources
- **WHEN** a sink returns a permanent outcome for one batch
- **THEN** the failure is logged with enough context for operators and does not silently discard records from other sources

### Requirement: Retryable HTTP Status Classification

The GCL adapter SHALL classify HTTP 429 and 408 as retryable, honoring the `Retry-After` header when present within a bounded maximum backoff. HTTP 400, 401, 403, and 404 SHALL remain fail-fast, and 401 SHALL keep the existing refresh-once behavior.

#### Scenario: 429 retries with Retry-After
- **WHEN** `entries:write` responds 429 with a `Retry-After` header
- **THEN** the adapter retries the same batch after the indicated delay and checkpoints only after acceptance

### Requirement: Provider-Neutral Sink Adapter Trait

A provider-neutral sink adapter trait SHALL define batch delivery, provider limit reporting, authentication, and response classification. The GCL adapter SHALL be implemented against this trait without changing the GCL wire format, authentication flows, or checkpoint format.

#### Scenario: GCL adapter conforms to the trait
- **WHEN** the core delivers a batch through the sink trait
- **THEN** the GCL adapter performs mapping, authentication, and classification while ingestion and checkpointing remain provider-neutral

