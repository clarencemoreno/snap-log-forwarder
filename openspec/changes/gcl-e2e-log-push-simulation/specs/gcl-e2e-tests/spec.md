## Purpose

Defines offline end-to-end tests for multiple JSONL sources and the first concrete provider adapter, Google Cloud Logging. These tests validate the provider boundary and local behavior; they do not prove real cloud credentials or delivery.

## ADDED Requirements

### Requirement: Multi-Source JSONL Harness

The suite SHALL spawn the compiled binary with two temporary JSONL files configured as separate sources and one local Wiremock server acting as fake token issuer and GCL receiver. Normal tests SHALL require no cloud credentials and SHALL make no external network calls.

#### Scenario: Interleaved sources
- **WHEN** complete records are appended alternately to both files
- **THEN** every record is delivered with correct source identity and original payload/timestamp

### Requirement: Incremental Record Handling

The suite SHALL cover a partial final line completed by a later append, malformed JSON followed by a valid record, configured startup backfill/tail behavior, and maximum line size handling.

#### Scenario: Partial line completed
- **WHEN** a JSON record is appended in two chunks with newline arriving in the second chunk
- **THEN** it is delivered once after becoming a complete line

#### Scenario: Malformed line does not hide later data
- **WHEN** an invalid complete line is followed by a valid record
- **THEN** the malformed-record policy is surfaced and the valid record remains processable

### Requirement: Checkpoint and File Lifecycle Tests

The suite SHALL verify per-source checkpoint persistence, restart recovery, truncation, file replacement/rotation, and graceful shutdown flush. Checkpoints SHALL advance only for records accepted by the sink.

#### Scenario: Restart replays only unacknowledged records
- **WHEN** the process restarts after some records were acknowledged and others were not
- **THEN** acknowledged offsets are not resent unnecessarily and unacknowledged records are retried, subject to the documented at-least-once crash window

#### Scenario: Rotation does not skip records
- **WHEN** a source file is replaced or truncated
- **THEN** records are handled according to the rotation policy without applying an old offset to unrelated file contents

### Requirement: GCL Contract, Authentication, and Retry Tests

The suite SHALL test schema-conformant `entries:write`, source timestamp preservation, sanitized credentials, token caching/refresh, 401 bounded refresh, 4xx permanent failure, and 5xx retry using Wiremock.

#### Scenario: 401 refresh bounded
- **WHEN** the first token receives 401 and the refreshed token succeeds
- **THEN** the same batch is accepted after one refresh and retry

#### Scenario: 5xx retry preserves checkpoint
- **WHEN** the mock returns 500 then 200
- **THEN** the same records are retried and their offsets advance only after 200

### Requirement: Provider Boundary

Tests SHALL exercise the provider-neutral sink outcome contract independently from GCL-specific mapping. AWS SigV4 behavior may be covered by deterministic signing tests without contacting AWS. Adding AWS SHALL NOT require changing JSONL tailing or checkpoint semantics.

#### Scenario: Provider adapter isolation
- **WHEN** a different sink adapter is selected
- **THEN** source parsing and checkpoint behavior remain provider-independent

### Requirement: Live Smoke Test Is Explicit

Any live provider smoke test SHALL be opt-in, clearly separated from normal tests, and guarded by explicit configuration and credential checks. It SHALL not run in the default test suite.

#### Scenario: Default tests stay offline
- **WHEN** the normal test suite runs
- **THEN** no cloud credentials are required and no traffic leaves the local test harness
