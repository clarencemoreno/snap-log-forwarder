## Purpose

Provides end-to-end integration tests that spawn the `snap-log-forwarder` binary and verify full pipeline behavior with mocked services using Wiremock and tempfile.

## ADDED Requirements

### Requirement: E2E Test Harness

The application SHALL provide an E2E test harness that spawns the binary as a child process and verifies behavior through mock services.

#### Scenario: App binary is spawned
- **WHEN** an E2E test runs
- **THEN** `cargo run` is executed as a child process with environment variables

#### Scenario: Mock server is started
- **WHEN** an E2E test runs
- **THEN** `wiremock::MockServer::start()` is called to simulate the Cloud API

#### Scenario: Temporary directory is created
- **WHEN** an E2E test runs
- **THEN** `tempfile::TempDir::new()` creates an isolated file system

### Requirement: JSON Structured Logging

The application SHALL output structured JSON logs when `RUST_LOG_JSON_PATH` is set for E2E test assertions.

#### Scenario: JSON log path is configured
- **WHEN** `RUST_LOG_JSON_PATH` environment variable is set
- **THEN** `tracing-subscriber` outputs JSON logs to the specified path

#### Scenario: Test harness parses JSON logs
- **WHEN** E2E test checks internal state
- **THEN** JSON log file is read and parsed to verify events

### Requirement: Happy Path Test

E2E test suite SHALL include a happy path test that verifies valid JSON file write results in a successful API call.

#### Scenario: Happy path test passes
- **WHEN** `test_e2e_happy_path` runs
- **THEN** mock server receives exactly 1 POST request with correct payload

### Requirement: Debouncing Test

E2E test suite SHALL include a debouncing test that verifies rapid writes are coalesced into a single API call.

#### Scenario: Debouncing test passes
- **WHEN** `test_e2e_debouncing_rapid_writes` runs with 10 rapid writes
- **THEN** mock server receives exactly 1 POST request (not 10)

### Requirement: Invalid JSON Test

E2E test suite SHALL include a test that verifies invalid JSON is dropped without sending to the API.

#### Scenario: Invalid JSON test passes
- **WHEN** `test_e2e_invalid_json_handling` runs with invalid JSON
- **THEN** mock server receives 0 POST requests

### Requirement: Retry Logic Test

E2E test suite SHALL include a test that verifies 5xx errors trigger exponential backoff retry up to max_retries.

#### Scenario: Retry test passes
- **WHEN** `test_e2e_retry_on_5xx` runs with 2x 500 errors then 200 OK
- **THEN** mock server receives exactly 3 POST requests with correct backoff timing

### Requirement: Auth Failure Test

E2E test suite SHALL include a test that verifies 4xx errors fail immediately without retry.

#### Scenario: Auth failure test passes
- **WHEN** `test_e2e_auth_failure_no_retry` runs with 401 error
- **THEN** mock server receives exactly 1 POST request (no retry)

### Requirement: Graceful Shutdown Test

E2E test suite SHALL include a test that verifies SIGINT triggers graceful shutdown.

#### Scenario: Graceful shutdown test passes
- **WHEN** `test_e2e_graceful_shutdown` runs and SIGINT is sent
- **THEN** process exits cleanly (exit code 0)

## Impact

This capability ensures the full pipeline behaves correctly in real-world scenarios with mocked services.

## Open Questions

None. E2E test coverage is well-defined.