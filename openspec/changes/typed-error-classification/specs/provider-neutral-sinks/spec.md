## ADDED Requirements

### Requirement: Typed Sink Outcomes

The sink boundary SHALL report per-record outcomes — `accepted`, `retryable` (with a retry delay), and `permanent` — as typed values instead of string errors, including partial batch acceptance where a provider supports it. The core SHALL advance each source's checkpoint only through its longest contiguous accepted prefix; rejected records SHALL remain recoverable and delivery for other sources SHALL continue independently.

#### Scenario: Retryable outcome preserves checkpoint
- **WHEN** a sink returns a retryable outcome for records in a batch
- **THEN** those records are retried after the reported delay and source offsets remain unchanged until acceptance

#### Scenario: Partial acceptance in a mixed batch
- **WHEN** a sink accepts some records and rejects others within one batch spanning multiple sources
- **THEN** accepted records are checkpointed per source through their contiguous accepted prefix, rejected records are replayed on restart, and records from unaffected sources continue to be delivered

#### Scenario: Permanent outcome is reported, not fatal to other sources
- **WHEN** a sink returns a permanent outcome for records in one batch
- **THEN** the failure is logged with enough context for operators and records from other sources are not silently discarded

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

