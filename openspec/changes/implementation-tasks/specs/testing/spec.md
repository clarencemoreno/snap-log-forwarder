## Purpose

Establishes a comprehensive testing strategy with unit tests using mockable traits and E2E tests using Wiremock for the Cloud Logging API simulator.

## ADDED Requirements

### Requirement: Unit Testing Infrastructure

The application SHALL use trait-based dependency injection to enable unit testing of individual modules with mocked dependencies.

#### Scenario: File system operations are mockable
- **WHEN** writing unit tests for the processor module
- **THEN** a `FileSystem` trait is mocked using `mockall` to simulate file read operations

#### Scenario: HTTP client operations are mockable
- **WHEN** writing unit tests for the sender module
- **THEN** an `HttpClient` trait is mocked using `mockall` to simulate API responses

#### Scenario: Configuration is testable
- **WHEN** writing unit tests for the config module
- **THEN** environment variables can be set and config parsed in isolation

### Requirement: Mockable Traits

The application SHALL define `FileSystem` and `HttpClient` traits with `#[mockall::automock]` attributes.

#### Scenario: FileSystem trait is defined
- **WHEN** the traits module is imported
- **THEN** a `FileSystem` trait exists with async `read_to_bytes` method

#### Scenario: HttpClient trait is defined
- **WHEN** the traits module is imported
- **THEN** an `HttpClient` trait exists with async `post_json` method

### Requirement: Unit Test Coverage

Each core module (config, processor, sender) SHALL have unit tests that verify logic in isolation.

#### Scenario: Processor unit tests cover valid JSON
- **WHEN** running `cargo test --lib processor`
- **THEN** tests verify valid JSON is parsed and returned

#### Scenario: Processor unit tests cover invalid JSON
- **WHEN** running `cargo test --lib processor`
- **THEN** tests verify invalid JSON returns `None` and logs a warning

#### Scenario: Sender unit tests cover retry logic
- **WHEN** running `cargo test --lib sender`
- **THEN** tests verify 5xx triggers retry, 4xx fails immediately

### Requirement: E2E Test Infrastructure

The application SHALL provide E2E tests that spawn the binary and verify end-to-end behavior with mocked services.

#### Scenario: Wiremock server is used for Cloud API
- **WHEN** running E2E tests
- **THEN** `wiremock` creates a mock HTTP server that simulates the Cloud API

#### Scenario: Temporary file system is used for testing
- **WHEN** running E2E tests
- **THEN** `tempfile` creates an isolated directory for test files

#### Scenario: JSON structured logs enable telemetry
- **WHEN** `RUST_LOG_JSON_PATH` is set
- **THEN** the application outputs structured JSON logs for test assertions

### Requirement: E2E Test Scenarios

The E2E test suite SHALL cover happy path, debouncing, invalid JSON, retry logic, auth failure, and graceful shutdown.

#### Scenario: Happy path test verifies single write
- **WHEN** running `cargo test --test e2e test_e2e_happy_path`
- **THEN** one POST request is sent to the mock API

#### Scenario: Debouncing test verifies rapid writes
- **WHEN** running `cargo test --test e2e test_e2e_debouncing_rapid_writes`
- **THEN** 10 rapid writes result in exactly 1 API call

#### Scenario: Invalid JSON test verifies no API call
- **WHEN** running `cargo test --test e2e test_e2e_invalid_json_handling`
- **THEN** no POST request is sent for invalid JSON

#### Scenario: Retry test verifies exponential backoff
- **WHEN** running `cargo test --test e2e test_e2e_retry_on_5xx`
- **THEN** 3 requests are sent (2 failures + 1 success) with backoff timing

#### Scenario: Auth failure test verifies no retry
- **WHEN** running `cargo test --test e2e test_e2e_auth_failure_no_retry`
- **THEN** exactly 1 POST request is sent for 4xx error

#### Scenario: Graceful shutdown test verifies SIGINT handling
- **WHEN** running `cargo test --test e2e test_e2e_graceful_shutdown`
- **THEN** the process exits cleanly on SIGINT

## Impact

This capability ensures the application is thoroughly tested with both unit and integration tests.

## Open Questions

None. Testing requirements are well-defined and cover all critical paths.