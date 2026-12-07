## ADDED Requirements

### Requirement: Per-Source Failure Isolation

A failure while reading one configured JSONL source SHALL NOT terminate delivery for other sources. The forwarder SHALL log the failure with the source path, skip that source, and resume reading it on a subsequent poll. Only systemic failures (invalid configuration, checkpoint write failure, sink-wide authentication rejection) SHALL terminate the process.

#### Scenario: Unreadable source does not stop others
- **WHEN** one configured source becomes unreadable while another continues to receive records
- **THEN** records from the readable source continue to be delivered and the failing source is retried on later polls

#### Scenario: Systemic failure remains fatal
- **WHEN** the checkpoint file cannot be written
- **THEN** the forwarder terminates with a fatal error rather than continuing without durable offsets

### Requirement: Scoped Retry Exhaustion

Retry exhaustion SHALL be handled by failure scope. When retries exhaust for records from one source while the sink is healthy, the forwarder SHALL park the offending batch, pause reading for that source only with capped backoff, and SHALL continue delivering and checkpointing records from other sources. Parked records SHALL replay after acceptance or restart. When failures indicate the sink itself is unavailable (authentication rejection, endpoint down, checkpoint write failure), the forwarder SHALL report the failure, exit non-zero, and leave offsets unchanged for replay on restart.

#### Scenario: Source-scoped exhaustion keeps healthy sources forwarding
- **WHEN** records from one source exhaust the retry budget while the sink remains healthy for other sources
- **THEN** the failing source is paused with its batch parked and warned about, while records from healthy sources continue to be delivered and checkpointed

#### Scenario: Parked records replay after recovery
- **WHEN** the parked batch is later accepted by the sink or the process restarts
- **THEN** the parked records are delivered and the source checkpoint advances through them

#### Scenario: Sink-wide exhaustion exits with offsets intact
- **WHEN** retries exhaust because the sink itself is unavailable
- **THEN** the forwarder exits non-zero with source offsets unchanged so all records replay on restart
