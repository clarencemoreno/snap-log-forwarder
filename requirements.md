***

# Requirements Document: Rust File Watcher & Cloud Logger

## 1. Project Overview
The objective is to build a lightweight, resilient Rust application that monitors a specific local JSON file for write modifications. Upon detecting a change, the application will read the updated JSON payload and push it to a designated Cloud Logging API via HTTP.

## 2. Functional Requirements
### 2.1 File Monitoring
*   **FR1.1**: The application must monitor a user-defined file path for write events.
*   **FR1.2**: The application must support both "overwrite" (file rewritten completely) and "append" (data added to the end) write patterns. *(Note: See Open Questions regarding which pattern to prioritize).*
*   **FR1.3**: The application must implement **debouncing** to prevent multiple rapid API calls if a single file save triggers multiple OS-level file system events.

### 2.2 Data Processing
*   **FR2.1**: Upon a debounced change event, the application must read the current contents of the file.
*   **FR2.2**: The application must validate that the file contents are valid JSON before attempting to push.
*   **FR2.3**: The application must parse the JSON into a generic structure (e.g., `serde_json::Value`) to allow for dynamic payloads, or a strictly defined schema if required by the target API.

### 2.3 Cloud Logging Integration
*   **FR3.1**: The application must send the parsed JSON payload to a configurable Cloud Logging API endpoint via HTTP POST/PUT.
*   **FR3.2**: The application must include necessary authentication headers (e.g., Bearer tokens, API keys) in the HTTP request.
*   **FR3.3**: The application must log the success or failure of the API push to its own local stdout/stderr.

## 3. Non-Functional Requirements
*   **NFR1 (Performance)**: The file watcher and HTTP client must run asynchronously to ensure the file watcher is never blocked by slow network responses.
*   **NFR2 (Reliability)**: If the Cloud API is unreachable or returns a 5xx error, the application should implement an exponential backoff retry mechanism (e.g., retry up to 3 times).
*   **NFR3 (Graceful Shutdown)**: The application must listen for OS interrupt signals (SIGINT/SIGTERM) and shut down gracefully, ensuring no in-flight HTTP requests are abruptly killed if possible.
*   **NFR4 (Resource Efficiency)**: The application should have a minimal memory and CPU footprint when idle.

## 4. Proposed Technical Stack (Rust Ecosystem)
To achieve these requirements, we propose the following Rust crates:
*   **Async Runtime**: `tokio` (for asynchronous execution and signal handling).
*   **File Watching**: `notify` (cross-platform file system watcher).
*   **JSON Parsing**: `serde` and `serde_json` (for serialization/deserialization).
*   **HTTP Client**: `reqwest` (with `rustls` or `native-tls` for secure HTTPS calls).
*   **Configuration**: `config` or `clap` (for parsing CLI arguments or environment variables).
*   **Logging (for the app itself)**: `tracing` and `tracing-subscriber` (for structured internal logging).

## 5. Configuration & Environment
The application should be configured via Environment Variables or a `.env` file to keep secrets safe:
*   `WATCH_FILE_PATH`: Path to the JSON file to monitor.
*   `CLOUD_LOG_API_URL`: The endpoint for the cloud logging API.
*   `CLOUD_LOG_API_KEY`: The authentication token/key.
*   `DEBOUNCE_MS`: (Optional) Milliseconds to debounce file events (Default: 500ms).
*   `RETRY_ATTEMPTS`: (Optional) Number of retries for failed API pushes (Default: 3).

## 6. Edge Cases & Error Handling
*   **File Deletion/Renaming**: If the watched file is deleted or moved, the app should not crash. It should wait for the file to be recreated or log a warning.
*   **Invalid JSON**: If the file is updated with invalid JSON, the app should log an error and *skip* the API push, rather than crashing.
*   **Network Partitions**: Handled via the retry/backoff mechanism (NFR2). If all retries fail, log the failure and return to watching the file.

## 7. Open Questions for LFM & User
Before we finalize the requirements and move to architecture, we need to clarify a few things:

1.  **Cloud Provider**: Which specific Cloud Logging API are we targeting? (e.g., Google Cloud Logging, AWS CloudWatch, Datadog, Splunk, or a custom internal webhook?) *This affects the payload structure and authentication method.*
2.  **File Write Pattern**: Is the JSON file being completely overwritten every time, or are new JSON lines being appended to it? *(Overwrite is easier to handle; append requires tracking file offsets or parsing line-delimited JSON).*
3.  **Payload Transformation**: Do we push the raw JSON exactly as it is in the file, or do we need to wrap it in a specific envelope/metadata required by the Cloud API?
4.  **Division of Labor**: How would you like to split the work between LFM and Qwen? (e.g., LFM writes the file-watcher logic, Qwen writes the HTTP/Cloud API logic?)

***

### Next Steps
Please share this document with LFM. Let me know what LFM thinks, what changes they suggest, and the answers to the **Open Questions**. Once we have a finalized spec, we can generate the `Cargo.toml` and start writing the code!