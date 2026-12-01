## Purpose

Defines provider-neutral incremental ingestion of multiple append-only JSONL files with per-source progress tracking and recovery.

## ADDED Requirements

### Requirement: Multiple Configured Sources

The application SHALL accept one or more configured JSONL paths and ingest each independently. Each emitted record SHALL retain a stable source identity, original parsed JSON, byte start/end offsets, and source timestamp fields without imposing a single schema across records.

#### Scenario: Interleaved sources
- **WHEN** records are appended to two configured paths in interleaved order
- **THEN** each complete record is emitted once in observed source order with its own source identity

### Requirement: Complete Line Parsing

The application SHALL parse each newline-terminated record independently. Incomplete trailing bytes SHALL be buffered; malformed lines SHALL follow the configured poison-record policy and SHALL NOT silently prevent subsequent valid lines from being considered.

#### Scenario: Partial trailing record
- **WHEN** a record is appended without its terminating newline
- **THEN** it is not delivered until the line is complete

#### Scenario: Malformed record followed by valid record
- **WHEN** one malformed complete line precedes a valid complete line
- **THEN** the malformed-line policy is surfaced and the valid line remains processable

### Requirement: Startup and File Lifecycle

Startup behavior SHALL explicitly select backfill from the start or tail from EOF. The reader SHALL detect truncation and file replacement/rotation and SHALL NOT apply an old offset to unrelated replacement contents. A configurable maximum record size SHALL bound memory use.

#### Scenario: Tail startup and replacement
- **WHEN** tail mode starts with an existing file and the path is later replaced
- **THEN** existing content is skipped at startup, the new generation starts at offset zero, and live unread data from the old open handle is drained before switching

### Requirement: Acknowledged Checkpoints

The application SHALL persist an independent checkpoint per source and SHALL advance it only after the corresponding record/batch is acknowledged by the selected sink. Delivery is at least once; crashes between sink acceptance and checkpoint persistence may cause replay. Checkpoints SHALL NOT contain credentials or full payloads.

#### Scenario: Sink failure preserves progress
- **WHEN** a sink returns retryable or permanent rejection for a record
- **THEN** that record's source checkpoint does not advance past it unless an explicit durable dead-letter policy has recorded the rejection
