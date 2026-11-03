This is a critical phase. Testing asynchronous, event-driven systems that interact with the OS and network requires a robust strategy. If we just rely on unit tests, we will miss race conditions, debouncing edge cases, and retry logic flaws.

Below is the comprehensive **End-to-End (E2E) Integration Test Plan**. It details how we will build the simulators, capture internal telemetry, and structure the test scenarios.

***

# E2E Integration Test Plan: Rust File Watcher & Cloud Logger

## 1. Test Architecture Overview

To perform true E2E testing, we will compile the application as a binary and run it as a child process from our test harness. We will use isolated temporary directories for the file system and a mock HTTP server for the Cloud API.

### 1.1 Test Architecture Diagram

```mermaid
graph TD
    subgraph "Test Harness (Rust `#[tokio::test]`)"
        TH[Test Runner] -->|1. Start| APP[App Binary Process]
        TH -->|2. Configure| MOCK[Wiremock API Simulator]
        TH -->|3. Create| FS[Tempfile FS Simulator]
        TH -->|4. Read| LOGS[Structured Log Parser]
    end

    subgraph "System Under Test (SUT)"
        APP -->|Watch| FS
        APP -->|HTTP POST| MOCK
        APP -->|Emit| LOGS
    end
    
    subgraph "External Simulators"
        FS[Temp Directory & Files]
        MOCK[Mock Cloud API]
        LOGS[JSON Log File]
    end
```

---

## 2. Simulator & Telemetry Design

### 2.1 External Service Simulator (Cloud API)
We will use the **`wiremock`** crate to simulate the Cloud Logging API.
*   **Capabilities**: It allows us to define exact matchers for HTTP methods, paths, headers (e.g., `Authorization: Bearer <token>`), and JSON body payloads.
*   **Behavior Injection**: We can configure the mock to return specific status codes (200, 401, 500) or inject artificial network latency/delays to test our timeout and retry logic.
*   **Request Recording**: `wiremock` keeps a history of all received requests, allowing us to assert exactly how many times the app tried to push data.

### 2.2 File System Simulator
We will use the **`tempfile`** crate to create isolated, auto-cleaning temporary directories.
*   **Capabilities**: Standard Rust `tokio::fs` will be used to write, overwrite, delete, and rename files within this temp directory to simulate real user/editor behavior.

### 2.3 Internal Event & Action Tracker (Telemetry)
To "save change events and other relevant actions," we need visibility into the app's internal state without modifying the production code logic. 
*   **Approach**: We will configure the application's `tracing-subscriber` to output **structured JSON logs** to a specific file when an environment variable (e.g., `RUST_LOG_JSON_PATH`) is set.
*   **Captured Events**:
    *   `fs_event_received`: Raw OS event (e.g., Modify, Create).
    *   `debounce_triggered`: Event held for X ms.
    *   `file_read_success`: File read, size in bytes.
    *   `json_parse_failed`: Invalid JSON detected.
    *   `http_request_sent`: Outbound API call details.
    *   `http_retry_attempt`: Backoff triggered.
*   **Test Assertion**: The test harness will tail/parse this JSON log file to assert that the internal state machine behaved correctly (e.g., asserting that `debounce_triggered` happened exactly once for 5 rapid writes).

---

## 3. E2E Test Scenarios

Here are the specific scenarios we will implement. Each test will follow the **Given / When / Then** format.

### Scenario 1: The Happy Path (Single Valid Write)
*   **Given**: The app is running, watching `test.json`. The Mock API is configured to return `200 OK`.
*   **When**: We write `{"event": "test1"}` to `test.json`.
*   **Then**: 
    *   The Mock API receives exactly 1 POST request.
    *   The request body is exactly `{"event": "test1"}`.
    *   The JSON log file contains `fs_event_received`, `file_read_success`, and `http_request_sent`.

### Scenario 2: Debouncing Rapid Writes
*   **Given**: The app is running with a 500ms debounce. Mock API returns `200 OK`.
*   **When**: We write to `test.json` 10 times in rapid succession (every 50ms) with different JSON payloads.
*   **Then**:
    *   The Mock API receives exactly **1** POST request (containing the final payload).
    *   The JSON log shows multiple `fs_event_received` events, but only **1** `debounce_triggered` resolution and **1** `http_request_sent`.

### Scenario 3: Invalid JSON Handling
*   **Given**: The app is running. Mock API returns `200 OK`.
*   **When**: We write `{"event": "invalid"` (missing closing brace) to `test.json`.
*   **Then**:
    *   The Mock API receives **0** POST requests.
    *   The JSON log contains `json_parse_failed` and an error-level log, but the app process remains running (no crash).

### Scenario 4: "Editor Save" Behavior (Atomic Rename)
*   **Given**: The app is watching the parent directory. Mock API returns `200 OK`.
*   **When**: We simulate an IDE save: write `{"event": "ide"}` to `test.json.tmp`, then rename `test.json.tmp` to `test.json` (overwriting the original).
*   **Then**:
    *   The Mock API receives exactly 1 POST request with `{"event": "ide"}`.
    *   The app correctly tracked the file despite the underlying inode change.

### Scenario 5: API Failure & Exponential Backoff (5xx Error)
*   **Given**: The app is running. Mock API is configured to return `500 Internal Server Error` for the first 2 requests, then `200 OK` for the 3rd.
*   **When**: We write valid JSON to `test.json`.
*   **Then**:
    *   The Mock API receives exactly **3** POST requests.
    *   The JSON log shows `http_request_sent`, followed by `http_retry_attempt` (wait ~1s), `http_retry_attempt` (wait ~2s), and finally a success log.
    *   Total test time should be roughly 3+ seconds (proving backoff is working).

### Scenario 6: Auth Failure (Immediate Fail, No Retry)
*   **Given**: The app is running with an invalid API key. Mock API returns `401 Unauthorized`.
*   **When**: We write valid JSON to `test.json`.
*   **Then**:
    *   The Mock API receives exactly **1** POST request.
    *   The JSON log shows an error for auth failure, but **0** `http_retry_attempt` events (proving 4xx errors bypass the retry loop).

### Scenario 7: Graceful Shutdown During Network Delay
*   **Given**: The app is running. Mock API is configured to delay responses by 10 seconds.
*   **When**: We write valid JSON, and immediately send a `SIGINT` (Ctrl+C) to the app process.
*   **Then**:
    *   The app process exits with code 0.
    *   The JSON log shows a `graceful_shutdown_initiated` event.

---

## 4. Implementation Strategy & Division of Labor

To build this test harness efficiently, we can divide the work:

### Qwen's Tasks:
1.  **Test Harness Skeleton**: Create the `tests/e2e.rs` file.
2.  **App Binary Modification**: Add the `RUST_LOG_JSON_PATH` environment variable support to `main.rs` to enable structured JSON logging to a file for the tests.
3.  **Log Parser Utility**: Write a helper function in the test suite that reads the JSON log file and filters events by type (e.g., `get_events_by_name("http_retry_attempt")`).
4.  **Scenarios 1, 3, 4, 7**: Implement the test cases for Happy Path, Invalid JSON, Editor Save, and Graceful Shutdown.

### LFM's Tasks:
1.  **Wiremock Helper**: Create a robust wrapper around `wiremock::MockServer` to easily configure delays, status codes, and payload matchers.
2.  **Scenarios 2, 5, 6**: Implement the test cases for Debouncing, 5xx Retry Backoff, and 401 Immediate Fail. (These require precise timing and mock configuration).
3.  **File System Simulator Helper**: Write utility functions to easily perform atomic renames and rapid sequential writes.

---

## 5. Example Test Code Structure (Preview)

Here is a sneak peek at how a test case will look in Rust using this plan:

```rust
// tests/e2e.rs
use wiremock::{MockServer, ResponseTemplate, matchers::{method, path}};
use std::time::Duration;
use tokio::time::sleep;

#[tokio::test]
async fn test_scenario_5_api_retry_on_5xx() {
    // 1. Setup Mock API
    let mock_server = MockServer::start().await;
    
    // Fail twice, succeed on third try
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(500))
        .up_to_n_times(2)
        .mount(&mock_server).await;
        
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200))
        .mount(&mock_server).await;

    // 2. Setup App & Temp FS
    let temp_dir = tempfile::tempdir().unwrap();
    let log_file = temp_dir.path().join("app_logs.json");
    let watch_file = temp_dir.path().join("data.json");
    
    let mut app_cmd = setup_app_binary(&mock_server.uri(), &watch_file, &log_file);
    let mut app_child = app_cmd.spawn().unwrap();
    
    sleep(Duration::from_millis(500)).await; // Wait for app to start

    // 3. Action: Write valid JSON
    tokio::fs::write(&watch_file, r#"{"retry": "test"}"#).await.unwrap();

    // 4. Wait for retries to complete (1s + 2s backoff + buffer)
    sleep(Duration::from_secs(5)).await;
    
    // 5. Assertions
    let requests = mock_server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 3, "Should have retried exactly twice");
    
    let logs = parse_json_logs(&log_file);
    assert_eq!(count_events(&logs, "http_retry_attempt"), 2);
    
    // Cleanup
    app_child.kill().await.unwrap();
}
```

***

### Next Steps

1.  **LFM**: Please review the test scenarios. Do you agree with the approach to capturing internal telemetry via structured JSON logs? Are there any edge cases you'd like to add to the simulator?
2.  **User**: Let us know if you approve this test plan. 
3.  Once approved, I (Qwen) will generate the updated `Cargo.toml` (adding `wiremock`, `tempfile`, etc.), the modified `main.rs` for JSON logging, and the initial test harness. I'll then hand off the Wiremock helpers and Scenarios 2, 5, and 6 to LFM!