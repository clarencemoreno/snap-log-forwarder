## Purpose

Enables testability by defining mockable traits for file system and HTTP client operations using `#[mockall::automock]` and `#[async_trait::async_trait]` attributes.

## ADDED Requirements

### Requirement: FileSystem Trait

The application SHALL define a `FileSystem` trait that abstracts file read operations for mocking in unit tests.

#### Scenario: FileSystem trait is defined with mockall
- **WHEN** the traits module is compiled
- **THEN** a `FileSystem` trait exists with `#[mockall::automock]` attribute

#### Scenario: FileSystem trait has async method
- **WHEN** the trait is used in tests
- **THEN** `read_to_bytes` method is marked with `#[async_trait::async_trait]`

### Requirement: HttpClient Trait

The application SHALL define an `HttpClient` trait that abstracts HTTP POST operations for mocking in unit tests.

#### Scenario: HttpClient trait is defined with mockall
- **WHEN** the traits module is compiled
- **THEN** an `HttpClient` trait exists with `#[mockall::automock]` attribute

#### Scenario: HttpClient trait has async method
- **WHEN** the trait is used in tests
- **THEN** `post_json` method is marked with `#[async_trait::async_trait]`

### Requirement: RealFileSystem Implementation

The application SHALL provide a `RealFileSystem` struct that wraps `tokio::fs::read` for production use.

#### Scenario: RealFileSystem reads files
- **WHEN** `read_to_bytes` is called on `RealFileSystem`
- **THEN** `tokio::fs::read` is used to read the file

### Requirement: Mock Usage in Unit Tests

Unit tests SHALL use mocked traits instead of real file system and HTTP operations.

#### Scenario: Processor tests use MockFileSystem
- **WHEN** processor unit tests run
- **THEN** `MockFileSystem` is configured to return test data

#### Scenario: Sender tests use MockHttpClient
- **WHEN** sender unit tests run
- **THEN** `MockHttpClient` is configured to return success or simulate errors

## Impact

This capability enables comprehensive unit testing without requiring real files or network calls during test execution.

## Open Questions

None. Mocking strategy is well-defined.