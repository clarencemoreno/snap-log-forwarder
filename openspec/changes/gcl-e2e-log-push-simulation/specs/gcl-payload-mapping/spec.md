## Purpose

Defines how source-neutral JSONL records are mapped to Google Cloud Logging `LogEntry` objects and sent through `entries:write`. JSONL ingestion itself is specified by `jsonl-ingestion`.

## ADDED Requirements

### Requirement: GCL entries:write Request Contract

When `SINK_PROVIDER=gcp`, the GCL adapter SHALL send `POST {GCL_ENDPOINT}/v2/entries:write` with `Content-Type: application/json` and a body of the form `{"entries":[...]}`.

#### Scenario: One source record maps to one GCL entry
- **WHEN** the GCL adapter receives one valid source record
- **THEN** it emits one entry in an `entries` array, subject to configured batching

### Requirement: Lossless Record Mapping and Provenance

Each GCL entry SHALL preserve the original JSON record under `jsonPayload`, include a configured `logName`, monitored resource, and stable source identity, and preserve a valid source timestamp when available. For Titan-Trader-style records, `timestamp_utc` is the source timestamp. If absent or invalid, use a documented UTC ingestion-time fallback. Map a recognized severity when available; otherwise use `INFO`.

#### Scenario: Source timestamp preserved
- **WHEN** a record contains a valid `timestamp_utc`
- **THEN** the GCL entry timestamp represents that same instant and `jsonPayload` equals the original record

#### Scenario: Source streams remain distinguishable
- **WHEN** records from two configured JSONL files are sent
- **THEN** each entry carries configured source identity in a supported label or payload metadata without altering the original payload

#### Scenario: Host resource configured safely
- **WHEN** the adapter creates a monitored resource
- **THEN** it uses explicit configuration or a supported host detector and does not assume `gce_instance` on an arbitrary host

### Requirement: Batching Within Provider Limits

The provider-neutral batcher SHALL flush according to configured maximum entry count, serialized byte size, or elapsed time, whichever limit is reached first. The GCL adapter SHALL split requests as needed to remain within configured GCL limits.

#### Scenario: Size split correct
- **WHEN** a batch exceeds the configured entry or byte limit
- **THEN** it is split into requests within both limits, with no record omitted or duplicated by the split operation

#### Scenario: Time-based flush
- **WHEN** pending records remain below size limits until the flush interval elapses
- **THEN** the batch is sent within the interval plus documented tolerance

### Requirement: Explicit Sink Outcomes

The GCL adapter SHALL classify successful 2xx responses as accepted, non-401 4xx responses as permanent failures, 401 as refreshable once, and 5xx/timeouts as retryable. Checkpoints SHALL advance only after acceptance.

#### Scenario: Server error retried
- **WHEN** the endpoint returns a retryable 5xx then 2xx
- **THEN** the same stable records are retried and accepted before their source checkpoints advance

#### Scenario: Bad request fails visibly
- **WHEN** the endpoint returns a non-401 4xx
- **THEN** the records are not silently checkpointed; the configured permanent-failure policy is applied and surfaced
