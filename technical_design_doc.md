This is an excellent next step. A solid Technical Design Document (TDD) ensures that both you, LFM, and I (Qwen) are aligned on the *how* before we write a single line of code. 

Below is the comprehensive Technical Design Document. It includes architectural diagrams (using Mermaid), component breakdowns, and a detailed implementation approach tailored specifically for Rust's concurrency and error-handling paradigms.

***

# Technical Design Document: Rust File Watcher & Cloud Logger

## 1. Architecture Overview

The application is designed as a **concurrent, event-driven pipeline** using Rust's `tokio` async runtime. It consists of three primary asynchronous tasks communicating via unbounded/bounded channels. This decoupling ensures that slow network operations never block the file system watcher.

### 1.1 High-Level Architecture Diagram

```mermaid
graph TD
    FS[Local File System] -->|OS Events| W[File Watcher Task]
    W -->|Debounced File Paths| P[Processor Task]
    P -->|Validated JSON Payloads| S[Cloud Sender Task]
    S -->|HTTP POST| API[Cloud Logging API]
    
    subgraph "Rust Application (Tokio Runtime)"
        W
        P
        S
    end
    
    CFG[Configuration / Env Vars] -.-> W
    CFG -.-> P
    CFG -.-> S
```

### 1.2 Sequence Diagram (Happy Path)

```mermaid
sequenceDiagram
    participant User as User/Script
    participant FS as File System
    participant Watcher as Watcher Task
    participant Processor as Processor Task
    participant Sender as Sender Task
    participant Cloud as Cloud API

    User->>FS: Writes JSON to file
    FS->>Watcher: Triggers Modify Event
    Note over Watcher: Debounces events (e.g., 500ms)
    Watcher->>Processor: Sends File Path via mpsc channel
    Processor->>FS: Reads file contents
    Processor->>Processor: Validates & Parses JSON
    Processor->>Sender: Sends Parsed JSON via mpsc channel
    Sender->>Cloud: HTTP POST (with Auth)
    Cloud-->>Sender: 200 OK
    Sender->>Sender: Logs Success
```

---

## 2. Component Design & Detailed Approach

### 2.1 Configuration (`config.rs`)
*   **Approach**: Use the `clap` crate for CLI arguments (allowing overrides) and `dotenvy` for loading `.env` files. 
*   **Implementation**: Create a `Config` struct. Use `clap`'s `derive` feature to map environment variables directly to struct fields.
*   **Key Fields**: `watch_path`, `api_url`, `api_key`, `debounce_ms`, `max_retries`.

### 2.2 File Watcher (`watcher.rs`)
*   **Approach**: Use the `notify` crate. 
*   **Crucial Edge Case (Editor Save Behavior)**: Many modern editors (VSCode, IntelliJ) do not just "modify" a file; they write to a temporary file, delete the original, and rename the temp file. 
    *   *Solution*: We must watch the **parent directory** of the target file, not just the file itself. We will filter the incoming events to only trigger when the specific target file is created or modified.
*   **Debouncing**: Use `notify-debouncer-full` (or `notify-debouncer-mini`) to automatically handle rapid successive events (like an editor saving multiple times or a script appending line-by-line).
*   **Output**: Sends the absolute path of the changed file to the Processor via a `tokio::sync::mpsc` channel.

### 2.3 Processor (`processor.rs`)
*   **Approach**: Receives file paths from the Watcher. Reads the file asynchronously using `tokio::fs`.
*   **Validation**: Parses the bytes using `serde_json::from_slice`. 
*   **Edge Case (Partial Writes)**: If the file is read while still being written, JSON parsing will fail. 
    *   *Solution*: If parsing fails, log a warning and drop the event. The debouncer and subsequent valid writes will eventually trigger a successful read. (Alternatively, we could implement a file-size stability check, but that adds complexity; dropping invalid JSON is safer and aligns with the requirements).
*   **Output**: Sends the `serde_json::Value` to the Sender via a second `tokio::sync::mpsc` channel.

### 2.4 Cloud Sender (`sender.rs`)
*   **Approach**: Uses `reqwest::Client` (configured with connection pooling). 
*   **Retry Logic**: Implements an exponential backoff loop. If the API returns a 5xx error or times out, it waits $2^n$ seconds before retrying, up to `max_retries`. 4xx errors (like 401 Unauthorized) should fail immediately without retrying.
*   **Output**: Logs success/failure using the `tracing` crate.

### 2.5 Main Orchestrator (`main.rs`)
*   **Approach**: Initializes the `tracing` subscriber, loads the `Config`, and spawns the three tasks.
*   **Graceful Shutdown**: Uses `tokio::signal::ctrl_c` to listen for SIGINT. When triggered, it aborts the tasks or drops the channel senders, allowing the tasks to finish their current work and exit cleanly.

---

## 3. Concurrency & Data Flow Model

To prevent backpressure from crashing the app (e.g., if the network is down but the file is being updated rapidly), we will use **bounded channels**.

```rust
// Channel 1: Watcher -> Processor
// Buffer size 100. If the processor is too slow, the watcher will yield.
let (path_tx, path_rx) = mpsc::channel::<PathBuf>(100);

// Channel 2: Processor -> Sender
// Buffer size 100. 
let (json_tx, json_rx) = mpsc::channel::<serde_json::Value>(100);
```

*Note: If the channel fills up, the `send().await` call will pause the sending task. This naturally throttles the file reading and network requests, protecting the application's memory footprint.*

---

## 4. Project Structure

```text
rust-cloud-logger/
├── Cargo.toml
├── .env.example
├── src/
│   ├── main.rs         # Entry point, task spawning, signal handling
│   ├── config.rs       # Configuration loading and validation
│   ├── watcher.rs      # File system monitoring and debouncing
│   ├── processor.rs    # File reading and JSON validation
│   ├── sender.rs       # HTTP client, retry logic, and API pushing
│   └── error.rs        # Custom error types using `thiserror`
```

---

## 5. Dependency Manifest (`Cargo.toml` Preview)

```toml
[package]
name = "rust-cloud-logger"
version = "0.1.0"
edition = "2021"

[dependencies]
# Async runtime
tokio = { version = "1", features = ["full"] }

# File watching
notify = "6"
notify-debouncer-full = "0.3"

# Serialization
serde = { version = "1", features = ["derive"] }
serde_json = "1"

# HTTP
reqwest = { version = "0.11", default-features = false, features = ["json", "rustls-tls"] }

# CLI & Config
clap = { version = "4", features = ["derive", "env"] }
dotenvy = "0.15"

# Logging & Error Handling
tracing = "0.1"
tracing-subscriber = { version = "0.3", features = ["env-filter"] }
thiserror = "1"
```

---

## 6. Testing Strategy

Since this app interacts with the OS and the Network, testing requires specific strategies:

1.  **Unit Tests**:
    *   Test JSON validation logic in `processor.rs` with valid, invalid, and edge-case JSON.
    *   Test the retry/backoff math in `sender.rs`.
2.  **Integration Tests (`tests/integration_test.rs`)**:
    *   Use the `mockito` or `wiremock` crate to spin up a local mock HTTP server.
    *   Create a temporary directory and file using `tempfile`.
    *   Write valid JSON to the temp file.
    *   Assert that the mock server receives the exact JSON payload with the correct headers.
    *   Write *invalid* JSON to the temp file and assert the mock server receives *nothing*.

---

## 7. Assumptions & Open Items for LFM

To proceed with coding, I have made the following assumptions based on the requirements. **LFM, please review and correct if necessary:**

1.  **Write Pattern**: I am assuming the file is **overwritten** completely on each save. (If it's append-only/JSONL, the Processor logic needs to change to read only the new bytes using file offsets).
2.  **Cloud API**: I am assuming a generic REST API that accepts a JSON body and an `Authorization: Bearer <token>` header. (If it requires a specific envelope, e.g., Datadog or GCP, we will add a `transform.rs` module).
3.  **Division of Labor**: 
    *   **Qwen (Me)**: Will implement `main.rs`, `config.rs`, `processor.rs`, and `error.rs`.
    *   **LFM**: Will implement `watcher.rs` (handling the tricky editor-save edge cases) and `sender.rs` (implementing the robust retry/backoff logic).

### Next Steps
1.  **LFM**: Please review this TDD. Do you agree with the channel architecture and the approach to the editor-save edge case?
2.  **User**: Please confirm the assumptions in Section 7.
3.  Once approved, I will generate the initial `Cargo.toml` and the foundational code (`main.rs`, `config.rs`, `error.rs`), and then hand off the `watcher.rs` implementation to LFM!