# OpenSpec: Task Execution Specs

> **ARCHIVED — superseded.** This was the initial-implementation task
> list (Cargo init, `rust-cloud-logger`, Qwen handoff). The project is
> now `snap-log-forwarder`; current work is tracked in
> `openspec/changes/provision-cloud-shell-runtime-contract/tasks.md`
> and the operator state in `HANDOFF.md`. Do not execute from this file.

## Instructions for LFM: Copy the specific task block below and give it to Qwen when it is time to execute that task.

### Task 1.1: Initialize Cargo project and define dependencies
**Target**: `Cargo.toml`
**Steps**:
1. Run `cargo init --name rust-cloud-logger`.
2. Add the following dependencies to `Cargo.toml`:
   - `tokio` (version "1", features = ["full"])
   - `notify` (version "6")
   - `notify-debouncer-full` (version "0.3")
   - `serde` (version "1", features = ["derive"])
   - `serde_json` (version "1")
   - `reqwest` (version "0.11", default-features = false, features = ["json", "rustls-tls"])
   - `clap` (version "4", features = ["derive", "env"])
   - `dotenvy` (version "0.15")
   - `tracing` (version "0.1")
   - `tracing-subscriber` (version "0.3", features = ["env-filter", "json"])
   - `thiserror` (version "1")
3. Add dev-dependencies: `wiremock` ("0.5"), `tempfile` ("3").
**Acceptance**: `cargo check` runs without errors.

### Task 1.2: Create custom error types
**Target**: `src/error.rs`
**Steps**:
1. Create `src/error.rs`.
2. Define an enum `AppError` using `thiserror::Error`.
3. Include variants for: `Io(#[from] std::io::Error)`, `Json(#[from] serde_json::Error)`, `Http(#[from] reqwest::Error)`, `Watch(#[from] notify::Error)`, and `Config(String)`.
4. Add a `src/lib.rs` or ensure `main.rs` declares `mod error;`.
**Acceptance**: Code compiles.

### Task 1.3: Define application configuration
**Target**: `src/config.rs`
**Steps**:
1. Create `src/config.rs`.
2. Define a `Config` struct using `clap::Parser`.
3. Add fields: `watch_path` (env: WATCH_FILE_PATH), `api_url` (env: CLOUD_LOG_API_URL), `api_key` (env: CLOUD_LOG_API_KEY), `debounce_ms` (env: DEBOUNCE_MS, default 500), `max_retries` (env: MAX_RETRIES, default 3).
4. Add a hidden field `log_json_path` (env: RUST_LOG_JSON_PATH) for E2E testing.
5. Implement a `load()` function that initializes `dotenvy` and parses the config.
**Acceptance**: Code compiles.

### Task 2.1: Implement file reading and JSON validation (Logic)
**Target**: `src/processor.rs`
**Steps**:
1. Create `src/processor.rs`.
2. Write an async function `read_and_validate(path: PathBuf) -> Result<Option<Value>, AppError>`.
3. Use `tokio::fs::read` to read the file.
4. Use `serde_json::from_slice` to parse the bytes.
5. If parsing fails, log a warning using `tracing::warn!` and return `Ok(None)`. Do not return an error.
6. If successful, return `Ok(Some(value))`.
**Acceptance**: Code compiles.

### Task 2.2: Implement processor channel loop
**Target**: `src/processor.rs`
**Steps**:
1. In `src/processor.rs`, write an async function `run_processor(mut rx: mpsc::Receiver<PathBuf>, tx: mpsc::Sender<Value>)`.
2. Use a `while let Some(path) = rx.recv().await` loop.
3. Call `read_and_validate(path)`.
4. If it returns `Some(value)`, send it via `tx.send(value).await`.
5. Handle channel closure gracefully.
**Acceptance**: Code compiles.

### Task 3.1: Setup basic file watcher
**Target**: `src/watcher.rs`
**Steps**:
1. Create `src/watcher.rs`.
2. Write an async function `start_watcher(config: Config, tx: mpsc::Sender<PathBuf>)`.
3. Use `notify_debouncer_full::new_debouncer` with `config.debounce_ms`.
4. Watch the **parent directory** of `config.watch_path` recursively (or non-recursively if preferred, but parent dir is required).
5. Set up a loop to receive events from the debouncer.
**Acceptance**: Code compiles.

### Task 3.2: Implement debouncing and atomic-save filtering
**Target**: `src/watcher.rs`
**Steps**:
1. Inside the event loop in `start_watcher`, iterate through the debounced events.
2. Check if the event path's file name matches the target file name from `config.watch_path`.
3. If it matches, send the absolute path through the `tx` channel.
4. Add `tracing::info!` logs for received events and filtered events.
**Acceptance**: Code compiles.

### Task 4.1: Implement HTTP client and basic POST
**Target**: `src/sender.rs`
**Steps**:
1. Create `src/sender.rs`.
2. Write an async function `send_payload(client: &reqwest::Client, config: &Config, payload: &Value) -> Result<(), AppError>`.
3. Use `client.post(&config.api_url)` to send the request.
4. Add header `Authorization: Bearer {config.api_key}`.
5. Send the JSON payload.
6. Check the response status. If it's 4xx, return an error immediately. If 5xx, return a specific retryable error.
**Acceptance**: Code compiles.

### Task 4.2: Implement exponential backoff retry logic
**Target**: `src/sender.rs`
**Steps**:
1. In `src/sender.rs`, write `run_sender(mut rx: mpsc::Receiver<Value>, config: Config)`.
2. Initialize a `reqwest::Client`.
3. Loop over `rx.recv().await`.
4. Implement a retry loop (up to `config.max_retries`).
5. If `send_payload` fails with a retryable error (5xx/timeout), wait using `tokio::time::sleep` for 2^attempt seconds, then retry.
6. If it succeeds or hits max retries, log the outcome and move to the next payload.
**Acceptance**: Code compiles.

### Task 5.1: Wire up channels, spawn tasks, and graceful shutdown
**Target**: `src/main.rs`
**Steps**:
1. Initialize `tracing_subscriber` (use JSON format if `log_json_path` is set, otherwise pretty).
2. Load `Config`.
3. Create two bounded `mpsc` channels (capacity 100): `path_tx/rx` and `json_tx/rx`.
4. Spawn `start_watcher`, `run_processor`, and `run_sender` as tokio tasks.
5. Use `tokio::signal::ctrl_c()` to wait for shutdown.
6. On shutdown, log "Graceful shutdown initiated", drop the senders, and await the tasks.
**Acceptance**: App runs, watches a dummy file, and shuts down cleanly on Ctrl+C.

### Task 5.2: Implement E2E test infrastructure with guard pattern
**Target**: `tests/e2e.rs`, `tests/app_guard.rs`
**Steps**:
1. Create `tests/app_guard.rs` with RAII-style `AppGuard` struct
2. Implement `Drop` trait for automatic process cleanup on test failure
3. Add `spawn_with_env()` method to start app with custom environment variables
4. Add `AppBuilder` for fluent configuration API
5. Update `tests/e2e.rs` to use guard pattern for all E2E tests
6. Implement 6 comprehensive E2E tests covering: happy path, debouncing, invalid JSON, retry logic, auth failure, graceful shutdown
**Acceptance**: All 6 E2E tests pass with guard pattern providing clean lifecycle management.
