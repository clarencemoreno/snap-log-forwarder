## ADDED Requirements

### Requirement: Per-Source Failure Isolation

A failure while reading one configured JSONL source SHALL NOT terminate delivery for other sources. The forwarder SHALL log the failure with the source path, skip that source, and resume reading it on a subsequent poll. Only systemic failures (invalid configuration, checkpoint write failure, unrecoverable authentication rejection) SHALL terminate the process.

#### Scenario: Unreadable source does not stop others
- **WHEN** one configured source becomes unreadable while another continues to receive records
- **THEN** records from the readable source continue to be delivered and the failing source is retried on later polls

#### Scenario: Systemic failure remains fatal
- **WHEN** the checkpoint file cannot be written
- **THEN** the forwarder terminates with a fatal error rather than continuing without durable offsets
