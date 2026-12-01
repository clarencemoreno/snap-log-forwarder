## Purpose

Defines how validated JSON log content is transformed into Google Cloud Logging `LogEntry` objects and shipped via the `entries:write` REST API in GCL mode.

## ADDED Requirements

### Requirement: GCL entries:write Request Contract

When `GCL_PROJECT_ID` is configured, the application SHALL send log data to `{GCL_ENDPOINT}/v2/entries:write` as a JSON body of the form `{"entries": [LogEntry, ...]}` using HTTP POST with `Content-Type: application/json`.

#### Scenario: Single object file maps to one entry batch
- **WHEN** the watched file contains a valid top-level JSON object and GCL mode is active
- **THEN** exactly one POST is sent to `/v2/entries:write` whose body contains an `entries` array of length 1

#### Scenario: Array file maps to multiple entries
- **WHEN** the watched file contains a valid top-level JSON array of N objects
- **THEN** one POST body contains an `entries` array of length N (subject to batch size limits)

### Requirement: LogEntry Field Mapping

Each LogEntry SHALL include: `logName` = `projects/{GCL_PROJECT_ID}/logs/{GCL_LOG_NAME}`, `resource` with `type` and `labels.project_id`, RFC 3339 UTC `timestamp`, `severity` (default `INFO`), and the original JSON object preserved verbatim under `jsonPayload`.

#### Scenario: Payload is lossless
- **WHEN** a log object `{"level":"warn","msg":"disk full"}` is forwarded
- **THEN** the corresponding entry's `jsonPayload` equals the original object exactly

#### Scenario: Required fields present
- **WHEN** any entry is sent
- **THEN** `logName`, `resource.type`, `resource.labels.project_id`, `timestamp`, and `jsonPayload` are all non-empty and `timestamp` parses as RFC 3339

### Requirement: Batching

The application SHALL accumulate entries and flush them in a single request when either `GCL_BATCH_MAX_ENTRIES` (default 100) or `GCL_BATCH_FLUSH_MS` (default 1000) is reached, whichever occurs first.

#### Scenario: Time-based flush
- **WHEN** fewer than max entries arrive but the flush interval elapses
- **THEN** the accumulated entries are sent in one request within the interval plus tolerance

#### Scenario: Size-based flush
- **WHEN** more than `GCL_BATCH_MAX_ENTRIES` entries are pending
- **THEN** they are split across requests each containing at most `GCL_BATCH_MAX_ENTRIES` entries

### Requirement: Response Handling

A 2xx response SHALL be treated as success. A 5xx response SHALL use the existing exponential backoff retry policy (`MAX_RETRIES`). A 4xx response other than 401 SHALL fail immediately without retry. A 401 response SHALL follow the token-refresh requirement in `gcl-auth-token`.

#### Scenario: Server error retried
- **WHEN** the endpoint returns 500 then 200
- **THEN** the same batch is retried and eventually succeeds

#### Scenario: Bad request fails fast
- **WHEN** the endpoint returns 400
- **THEN** no retry is attempted and the batch is dropped with a warning
