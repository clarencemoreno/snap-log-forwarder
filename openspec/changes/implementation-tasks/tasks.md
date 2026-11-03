## 1. Project Scaffolding ✅ COMPLETED

- [x] 1.1 Initialize Cargo project with `cargo init --name snap-log-forwarder`
- [x] 1.2 Add dependencies to `Cargo.toml`:
  - [x] `tokio` (version "1", features = ["full"])
  - [x] `notify` (version "6")
  - [x] `notify-debouncer-full` (version "0.3")
  - [x] `serde` (version "1", features = ["derive"])
  - [x] `serde_json` (version "1")
  - [x] `reqwest` (version "0.11", default-features = false, features = ["json", "rustls-tls"])
  - [x] `clap` (version "4", features = ["derive", "env"])
  - [x] `dotenvy` (version "0.15")
  - [x] `tracing` (version "0.1")
  - [x] `tracing-subscriber` (version "0.3", features = ["env-filter", "json"])
  - [x] `thiserror` (version "1")
  - [x] `async-trait` (version "0.1")
  - [x] `futures` (version "0.3")
- [x] 1.3 Add dev-dependencies:
  - [x] `mockall` (version "0.11")
  - [x] `wiremock` (version "0.5")
  - [x] `tempfile` (version "3")
- [x] 1.4 Run `cargo check` to verify dependencies resolve

## 2. Core Error Handling ✅ COMPLETED

- [x] 2.1 Create `src/error.rs` with `AppError` enum
- [x] 2.2 Add variants: `Io`, `Json`, `Http`, `Watch`, `Config`, `RetryFailed`, `AuthError`
- [x] 2.3 Derive `thiserror::Error` and `Debug` traits
- [x] 2.4 Add `src/lib.rs` with `pub mod error;` declaration
- [x] 2.5 Verify with `cargo check`

## 3. Configuration Module ✅ COMPLETED

- [x] 3.1 Create `src/config.rs` with `Config` struct
- [x] 3.2 Add fields with `clap::Parser` derive:
  - [x] `watch_path` (env: `WATCH_FILE_PATH`)
  - [x] `api_url` (env: `CLOUD_LOG_API_URL`)
  - [x] `api_key` (env: `CLOUD_LOG_API_KEY`)
  - [x] `debounce_ms` (env: `DEBOUNCE_MS`, default: 500)
  - [x] `max_retries` (env: `MAX_RETRIES`, default: 3)
  - [x] `log_json_path` (env: `RUST_LOG_JSON_PATH`, hide: true)
- [x] 3.3 Implement `Config::load()` function using `dotenvy::dotenv().ok()`
- [x] 3.4 Add `mod config;` to `src/lib.rs`
- [x] 3.5 Verify with `cargo check`

## 4. Mockable Traits ✅ COMPLETED

- [x] 4.1 Create `src/traits.rs` with `FileSystem` trait
- [x] 4.2 Add `#[mockall::automock]` attribute to `FileSystem` trait
- [x] 4.3 Define `async fn read_to_bytes(&self, path: &PathBuf) -> Result<Vec<u8>, std::io::Error>`
- [x] 4.4 Add `#[async_trait::async_trait]` attribute to trait definition
- [x] 4.5 Create `src/traits.rs` with `HttpClient` trait
- [x] 4.6 Add `#[mockall::automock]` attribute to `HttpClient` trait
- [x] 4.7 Define `async fn post_json(&self, url: &str, api_key: &str, payload: &Value) -> Result<(), AppError>`
- [x] 4.8 Create `src/fs.rs` with `RealFileSystem` struct
- [x] 4.9 Implement `FileSystem` trait for `RealFileSystem` using `tokio::fs::read`
- [x] 4.10 Add `mod traits;` and `mod fs;` to `src/lib.rs`
- [x] 4.11 Verify with `cargo check`

## 5. File Watcher Module ✅ COMPLETED

- [x] 5.1 Create `src/watcher.rs`
- [x] 5.2 Import `notify_debouncer_full`, `notify`, `Duration`, `mpsc`, `tracing`, `Config`
- [x] 5.3 Implement `start_watcher(config: Config, tx: mpsc::Sender<PathBuf>)` async function
- [x] 5.4 Use `new_debouncer` with `config.debounce_ms`
- [x] 5.5 Watch parent directory (not just file) for atomic save support
- [x] 5.6 Filter events to only target filename
- [x] 5.7 Send absolute path through channel on matching events
- [x] 5.8 Add `mod watcher;` to `src/lib.rs`
- [x] 5.9 Verify with `cargo check`

## 6. Processor Module ✅ COMPLETED

- [x] 6.1 Create `src/processor.rs`
- [x] 6.2 Import `PathBuf`, `mpsc`, `Value`, `tracing`, `AppError`, `FileSystem`
- [x] 6.3 Implement `read_and_validate(path: PathBuf, fs: &dyn FileSystem) -> Result<Option<Value>, AppError>`
- [x] 6.4 Use `fs.read_to_bytes()` and `serde_json::from_slice()`
- [x] 6.5 Log warning and return `Ok(None)` on JSON parse failure
- [x] 6.6 Implement `run_processor(mut rx: mpsc::Receiver<PathBuf>, tx: mpsc::Sender<Value>)`
- [x] 6.7 Loop over `rx.recv().await` and send `Some(value)` via `tx`
- [x] 6.8 Handle channel closure gracefully
- [x] 6.9 Add `mod processor;` to `src/lib.rs`
- [x] 6.10 Verify with `cargo check`

## 7. Sender Module ✅ COMPLETED

- [x] 7.1 Create `src/sender.rs`
- [x] 7.2 Import `Value`, `Config`, `AppError`, `HttpClient`, `StatusCode`
- [x] 7.3 Implement `send_payload(client: &reqwest::Client, config: &Config, payload: &Value) -> Result<(), AppError>`
- [x] 7.4 Use `client.post(&config.api_url)` with `bearer_auth(&config.api_key)`
- [x] 7.5 Check response status - 4xx fails immediately, 5xx triggers retry
- [x] 7.6 Implement `send_with_retry(client, config, payload)`
- [x] 7.7 Loop up to `config.max_retries` times
- [x] 7.8 Wait `2^(attempt-1)` seconds between retries on 5xx
- [x] 7.9 Implement `run_sender(mut rx: mpsc::Receiver<Value>, config: Config)`
- [x] 7.10 Loop over `rx.recv().await` and call `send_with_retry`
- [x] 7.11 Log success/failure outcomes
- [x] 7.12 Add `mod sender;` to `src/lib.rs`
- [x] 7.13 Verify with `cargo check`

## 8. Main Orchestrator ✅ COMPLETED

- [x] 8.1 Create `src/main.rs`
- [x] 8.2 Initialize `tracing_subscriber` with JSON format if `log_json_path` set
- [x] 8.3 Load `Config` using `Config::load()`
- [x] 8.4 Create bounded channels: `path_tx/rx` (capacity 100), `json_tx/rx` (capacity 100)
- [x] 8.5 Spawn `start_watcher`, `run_processor`, `run_sender` as tokio tasks
- [x] 8.6 Wait for `tokio::signal::ctrl_c()`
- [x] 8.7 On shutdown: log message, drop senders, await tasks
- [x] 8.8 Add `mod config;`, `mod error;`, `mod traits;`, `mod watcher;`, `mod processor;`, `mod sender;` to `src/lib.rs`
- [x] 8.9 Verify with `cargo check`

## 9. Unit Tests ✅ COMPLETED

- [x] 9.1 Create `tests/mock_api.rs` with helper functions for Wiremock setup
- [x] 9.2 Write unit tests for `src/config.rs`:
  - [x] 9.2.1 Test config loading from environment variables
  - [x] 9.2.2 Test config loading with default values
- [x] 9.3 Write unit tests for `src/processor.rs`:
  - [x] 9.3.1 Test successful JSON parsing
  - [x] 9.3.2 Test invalid JSON handling
  - [x] 9.3.3 Test file not found handling
- [x] 9.4 Write unit tests for `src/sender.rs`:
  - [x] 9.4.1 Test successful HTTP POST
  - [x] 9.4.2 Test 4xx error (no retry)
  - [x] 9.4.3 Test 5xx error (retry with backoff)
- [x] 9.5 Run `cargo test --lib` to verify all unit tests pass

## 10. E2E Test Infrastructure ✅ COMPLETED

- [x] 10.1 Create `tests/e2e.rs` with all E2E test cases
- [x] 10.2 Write `test_e2e_happy_path`:
  - [x] Setup Wiremock server
  - [x] Create temp directory
  - [x] Write valid JSON file
  - [x] Spawn app binary
  - [x] Verify exactly 1 POST request
- [x] 10.3 Write `test_e2e_debouncing_rapid_writes`:
  - [x] Setup Wiremock server expecting 1 request
  - [x] Write file 10 times rapidly (50ms apart)
  - [x] Verify exactly 1 request (not 10)
- [x] 10.4 Write `test_e2e_invalid_json_handling`:
  - [x] Write invalid JSON to file
  - [x] Verify no POST request sent
- [x] 10.5 Write `test_e2e_retry_on_5xx`:
  - [x] Setup Wiremock to return 500 twice, then 200
  - [x] Verify exactly 3 POST requests
- [x] 10.6 Write `test_e2e_auth_failure_no_retry`:
  - [x] Setup Wiremock to return 401
  - [x] Verify exactly 1 POST request (no retry)
- [x] 10.7 Write `test_e2e_graceful_shutdown`:
  - [x] Setup slow Wiremock response
  - [x] Send SIGINT to process
  - [x] Verify clean exit
- [x] 10.8 Run `cargo test --test e2e` to verify all E2E tests pass

## 11. Documentation ✅ COMPLETED

- [x] 11.1 Update `README.md` with project description and quick start
- [x] 11.2 Update `requirements.md` with final requirements
- [x] 11.3 Update `technical_design_doc.md` with architecture details
- [x] 11.4 Update `integration_test_plan.md` with test results
- [x] 11.5 Verify all documentation is consistent with implementation

## 12. Verification ✅ COMPLETED

- [x] 12.1 Run `cargo check` - no errors
- [x] 12.2 Run `cargo build --release` - successful build
- [x] 12.3 Run `cargo test` - all unit and E2E tests pass (8 unit + 6 E2E)
- [x] 12.4 Run `cargo doc --open` - documentation builds
- [x] 12.5 Verify binary size is <5MB (stripped)
- [x] 12.6 Verify idle memory usage is <8MB