## 1. Project Scaffolding

- [ ] 1.1 Initialize Cargo project with `cargo init --name snap-log-forwarder`
- [ ] 1.2 Add dependencies to `Cargo.toml`:
  - [ ] `tokio` (version "1", features = ["full"])
  - [ ] `notify` (version "6")
  - [ ] `notify-debouncer-full` (version "0.3")
  - [ ] `serde` (version "1", features = ["derive"])
  - [ ] `serde_json` (version "1")
  - [ ] `reqwest` (version "0.11", default-features = false, features = ["json", "rustls-tls"])
  - [ ] `clap` (version "4", features = ["derive", "env"])
  - [ ] `dotenvy` (version "0.15")
  - [ ] `tracing` (version "0.1")
  - [ ] `tracing-subscriber` (version "0.3", features = ["env-filter", "json"])
  - [ ] `thiserror` (version "1")
  - [ ] `async-trait` (version "0.1")
  - [ ] `futures` (version "0.3")
- [ ] 1.3 Add dev-dependencies:
  - [ ] `mockall` (version "0.11")
  - [ ] `wiremock` (version "0.5")
  - [ ] `tempfile` (version "3")
- [ ] 1.4 Run `cargo check` to verify dependencies resolve

## 2. Core Error Handling

- [ ] 2.1 Create `src/error.rs` with `AppError` enum
- [ ] 2.2 Add variants: `Io`, `Json`, `Http`, `Watch`, `Config`, `RetryFailed`, `AuthError`
- [ ] 2.3 Derive `thiserror::Error` and `Debug` traits
- [ ] 2.4 Add `src/lib.rs` with `pub mod error;` declaration
- [ ] 2.5 Verify with `cargo check`

## 3. Configuration Module

- [ ] 3.1 Create `src/config.rs` with `Config` struct
- [ ] 3.2 Add fields with `clap::Parser` derive:
  - [ ] `watch_path` (env: `WATCH_FILE_PATH`)
  - [ ] `api_url` (env: `CLOUD_LOG_API_URL`)
  - [ ] `api_key` (env: `CLOUD_LOG_API_KEY`)
  - [ ] `debounce_ms` (env: `DEBOUNCE_MS`, default: 500)
  - [ ] `max_retries` (env: `MAX_RETRIES`, default: 3)
  - [ ] `log_json_path` (env: `RUST_LOG_JSON_PATH`, hide: true)
- [ ] 3.3 Implement `Config::load()` function using `dotenvy::dotenv().ok()`
- [ ] 3.4 Add `mod config;` to `src/lib.rs`
- [ ] 3.5 Verify with `cargo check`

## 4. Mockable Traits

- [ ] 4.1 Create `src/traits.rs` with `FileSystem` trait
- [ ] 4.2 Add `#[mockall::automock]` attribute to `FileSystem` trait
- [ ] 4.3 Define `async fn read_to_bytes(&self, path: &PathBuf) -> Result<Vec<u8>, std::io::Error>`
- [ ] 4.4 Add `#[async_trait::async_trait]` attribute to trait definition
- [ ] 4.5 Create `src/traits.rs` with `HttpClient` trait
- [ ] 4.6 Add `#[mockall::automock]` attribute to `HttpClient` trait
- [ ] 4.7 Define `async fn post_json(&self, url: &str, api_key: &str, payload: &Value) -> Result<(), AppError>`
- [ ] 4.8 Create `src/fs.rs` with `RealFileSystem` struct
- [ ] 4.9 Implement `FileSystem` trait for `RealFileSystem` using `tokio::fs::read`
- [ ] 4.10 Add `mod traits;` and `mod fs;` to `src/lib.rs`
- [ ] 4.11 Verify with `cargo check`

## 5. File Watcher Module

- [ ] 5.1 Create `src/watcher.rs`
- [ ] 5.2 Import `notify_debouncer_full`, `notify`, `Duration`, `mpsc`, `tracing`, `Config`
- [ ] 5.3 Implement `start_watcher(config: Config, tx: mpsc::Sender<PathBuf>)` async function
- [ ] 5.4 Use `new_debouncer` with `config.debounce_ms`
- [ ] 5.5 Watch parent directory (not just file) for atomic save support
- [ ] 5.6 Filter events to only target filename
- [ ] 5.7 Send absolute path through channel on matching events
- [ ] 5.8 Add `mod watcher;` to `src/lib.rs`
- [ ] 5.9 Verify with `cargo check`

## 6. Processor Module

- [ ] 6.1 Create `src/processor.rs`
- [ ] 6.2 Import `PathBuf`, `mpsc`, `Value`, `tracing`, `AppError`, `FileSystem`
- [ ] 6.3 Implement `read_and_validate(path: PathBuf, fs: &dyn FileSystem) -> Result<Option<Value>, AppError>`
- [ ] 6.4 Use `fs.read_to_bytes()` and `serde_json::from_slice()`
- [ ] 6.5 Log warning and return `Ok(None)` on JSON parse failure
- [ ] 6.6 Implement `run_processor(mut rx: mpsc::Receiver<PathBuf>, tx: mpsc::Sender<Value>)`
- [ ] 6.7 Loop over `rx.recv().await` and send `Some(value)` via `tx`
- [ ] 6.8 Handle channel closure gracefully
- [ ] 6.9 Add `mod processor;` to `src/lib.rs`
- [ ] 6.10 Verify with `cargo check`

## 7. Sender Module

- [ ] 7.1 Create `src/sender.rs`
- [ ] 7.2 Import `Value`, `Config`, `AppError`, `HttpClient`, `StatusCode`
- [ ] 7.3 Implement `send_payload(client: &reqwest::Client, config: &Config, payload: &Value) -> Result<(), AppError>`
- [ ] 7.4 Use `client.post(&config.api_url)` with `bearer_auth(&config.api_key)`
- [ ] 7.5 Check response status - 4xx fails immediately, 5xx triggers retry
- [ ] 7.6 Implement `send_with_retry(client, config, payload)`
- [ ] 7.7 Loop up to `config.max_retries` times
- [ ] 7.8 Wait `2^(attempt-1)` seconds between retries on 5xx
- [ ] 7.9 Implement `run_sender(mut rx: mpsc::Receiver<Value>, config: Config)`
- [ ] 7.10 Loop over `rx.recv().await` and call `send_with_retry`
- [ ] 7.11 Log success/failure outcomes
- [ ] 7.12 Add `mod sender;` to `src/lib.rs`
- [ ] 7.13 Verify with `cargo check`

## 8. Main Orchestrator

- [ ] 8.1 Create `src/main.rs`
- [ ] 8.2 Initialize `tracing_subscriber` with JSON format if `log_json_path` set
- [ ] 8.3 Load `Config` using `Config::load()`
- [ ] 8.4 Create bounded channels: `path_tx/rx` (capacity 100), `json_tx/rx` (capacity 100)
- [ ] 8.5 Spawn `start_watcher`, `run_processor`, `run_sender` as tokio tasks
- [ ] 8.6 Wait for `tokio::signal::ctrl_c()`
- [ ] 8.7 On shutdown: log message, drop senders, await tasks
- [ ] 8.8 Add `mod config;`, `mod error;`, `mod traits;`, `mod watcher;`, `mod processor;`, `mod sender;` to `src/lib.rs`
- [ ] 8.9 Verify with `cargo check`

## 9. Unit Tests

- [ ] 9.1 Create `tests/mock_api.rs` with helper functions for Wiremock setup
- [ ] 9.2 Write unit tests for `src/config.rs`:
  - [ ] 9.2.1 Test config loading from environment variables
  - [ ] 9.2.2 Test config loading with default values
- [ ] 9.3 Write unit tests for `src/processor.rs`:
  - [ ] 9.3.1 Test successful JSON parsing
  - [ ] 9.3.2 Test invalid JSON handling
  - [ ] 9.3.3 Test file not found handling
- [ ] 9.4 Write unit tests for `src/sender.rs`:
  - [ ] 9.4.1 Test successful HTTP POST
  - [ ] 9.4.2 Test 4xx error (no retry)
  - [ ] 9.4.3 Test 5xx error (retry with backoff)
- [ ] 9.5 Run `cargo test --lib` to verify all unit tests pass

## 10. E2E Test Infrastructure

- [ ] 10.1 Create `tests/e2e.rs` with all E2E test cases
- [ ] 10.2 Write `test_e2e_happy_path`:
  - [ ] Setup Wiremock server
  - [ ] Create temp directory
  - [ ] Write valid JSON file
  - [ ] Spawn app binary
  - [ ] Verify exactly 1 POST request
- [ ] 10.3 Write `test_e2e_debouncing_rapid_writes`:
  - [ ] Setup Wiremock server expecting 1 request
  - [ ] Write file 10 times rapidly (50ms apart)
  - [ ] Verify exactly 1 request (not 10)
- [ ] 10.4 Write `test_e2e_invalid_json_handling`:
  - [ ] Write invalid JSON to file
  - [ ] Verify no POST request sent
- [ ] 10.5 Write `test_e2e_retry_on_5xx`:
  - [ ] Setup Wiremock to return 500 twice, then 200
  - [ ] Verify exactly 3 POST requests
- [ ] 10.6 Write `test_e2e_auth_failure_no_retry`:
  - [ ] Setup Wiremock to return 401
  - [ ] Verify exactly 1 POST request (no retry)
- [ ] 10.7 Write `test_e2e_graceful_shutdown`:
  - [ ] Setup slow Wiremock response
  - [ ] Send SIGINT to process
  - [ ] Verify clean exit
- [ ] 10.8 Run `cargo test --test e2e` to verify all E2E tests pass

## 11. Documentation

- [ ] 11.1 Update `README.md` with project description and quick start
- [ ] 11.2 Update `requirements.md` with final requirements
- [ ] 11.3 Update `technical_design_doc.md` with architecture details
- [ ] 11.4 Update `integration_test_plan.md` with test results
- [ ] 11.5 Verify all documentation is consistent with implementation

## 12. Verification

- [ ] 12.1 Run `cargo check` - no errors
- [ ] 12.2 Run `cargo build --release` - successful build
- [ ] 12.3 Run `cargo test` - all unit and E2E tests pass
- [ ] 12.4 Run `cargo doc --open` - documentation builds
- [ ] 12.5 Verify binary size is <5MB (stripped)
- [ ] 12.6 Verify idle memory usage is <8MB