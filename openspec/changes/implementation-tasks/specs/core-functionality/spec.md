## Purpose

Enables the `snap-log-forwarder` to monitor a local JSON file for write modifications and reliably push the updated JSON payload to a Cloud Logging API via HTTP.

## ADDED Requirements

### Requirement: File Monitoring

The application SHALL monitor a user-defined file path for write events and support both "overwrite" and "append" write patterns with debouncing to prevent multiple rapid API calls.

#### Scenario: Single file write triggers one API call
- **WHEN** a valid JSON file is written once
- **THEN** exactly one HTTP POST request is sent to the Cloud API

#### Scenario: Debouncing coalesces rapid writes
- **WHEN** the file is written 10 times rapidly (every 50ms)
- **THEN** exactly one HTTP POST request is sent (after debounce window)

#### Scenario: Atomic save (IDE rename) is detected
- **WHEN** an editor performs atomic save (write to temp file, rename to target)
- **THEN** the change is detected and one HTTP POST request is sent

### Requirement: JSON Validation

The application SHALL validate that file contents are valid JSON before attempting to push, and drop invalid JSON with a warning log.

#### Scenario: Valid JSON is processed
- **WHEN** the file contains valid JSON
- **THEN** the payload is parsed and sent to the Cloud API

#### Scenario: Invalid JSON is dropped
- **WHEN** the file contains invalid JSON
- **THEN** no HTTP request is sent and a warning is logged

#### Scenario: Partial write is handled gracefully
- **WHEN** the file is read while still being written
- **THEN** the read fails gracefully, a warning is logged, and the event is dropped

### Requirement: Cloud Logging Integration

The application SHALL send the parsed JSON payload to a configurable Cloud Logging API endpoint via HTTP POST with authentication headers and robust error handling.

#### Scenario: Successful API call
- **WHEN** the Cloud API returns 200 OK
- **THEN** success is logged and no retries are attempted

#### Scenario: 5xx error triggers exponential backoff retry
- **WHEN** the Cloud API returns a 5xx error
- **THEN** the application retries up to max_retries times with exponential backoff (2^n seconds)

#### Scenario: 4xx error fails immediately
- **WHEN** the Cloud API returns a 4xx error
- **THEN** the request fails immediately without retry

### Requirement: Graceful Shutdown

The application SHALL listen for OS interrupt signals (SIGINT/SIGTERM) and shut down gracefully without abruptly killing in-flight HTTP requests.

#### Scenario: Ctrl+C triggers graceful shutdown
- **WHEN** SIGINT is received
- **THEN** the application logs shutdown initiation, drops channel senders, and awaits all tasks

## Impact

This capability defines the core behavior of `snap-log-forwarder`. All implementation must align with these requirements.

## Open Questions

None. All requirements are well-defined and testable.