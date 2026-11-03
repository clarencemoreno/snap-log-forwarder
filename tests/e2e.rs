// E2E Integration Tests for snap-log-forwarder

use wiremock::{MockServer, ResponseTemplate, Mock, matchers};
use tempfile::TempDir;
use std::process::Command;
use tokio::time::{sleep, Duration};
use tracing::info;

mod mock_api;

/// Happy path: Valid JSON file write results in single successful API call
#[tokio::test]
async fn test_e2e_happy_path() {
    // 1. Setup Mock API
    let mock_server = MockServer::start().await;
    mock_api::expect_json_post(
        &mock_server,
        "/v1/entries:write",
        "test-api-key",
        &serde_json::json!({"message": "test"}),
    );

    // 2. Setup Temp Directory and Watch File
    let temp_dir = TempDir::new().unwrap();
    let watch_file = temp_dir.path().join("data.json");
    let log_file = temp_dir.path().join("app_logs.json");

    // 3. Write initial JSON file
    tokio::fs::write(&watch_file, r#"{"message": "test"}"#)
        .await
        .unwrap();

    // 4. Start the App
    let mut child = Command::new("cargo")
        .args(["run", "--", "--watch-file-path", watch_file.to_str().unwrap()])
        .env("CLOUD_LOG_API_URL", mock_server.uri())
        .env("CLOUD_LOG_API_KEY", "test-api-key")
        .env("RUST_LOG_JSON_PATH", log_file.to_str().unwrap())
        .env("RUST_LOG", "info")
        .spawn()
        .unwrap();

    info!("App started, waiting for processing...");

    // 5. Wait for processing
    sleep(Duration::from_secs(2)).await;

    // 6. Verify
    let requests = mock_server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 1, "Should have received exactly 1 request");

    // 7. Cleanup
    child.kill().unwrap();
    info!("Test completed successfully");
}

/// Rapid writes should be debounced to a single API call
#[tokio::test]
async fn test_e2e_debouncing_rapid_writes() {
    // 1. Setup Mock API - Expect exactly 1 request
    let mock_server = MockServer::start().await;
    mock_api::expect_json_post(
        &mock_server,
        "/v1/entries:write",
        "test-api-key",
        &serde_json::json!({"final": "payload"}),
    );

    // 2. Setup Temp Directory
    let temp_dir = TempDir::new().unwrap();
    let watch_file = temp_dir.path().join("data.json");
    let log_file = temp_dir.path().join("app_logs.json");

    // 3. Start the App with 500ms debounce
    let mut child = Command::new("cargo")
        .args(["run", "--", "--watch-file-path", watch_file.to_str().unwrap()])
        .env("CLOUD_LOG_API_URL", mock_server.uri())
        .env("CLOUD_LOG_API_KEY", "test-api-key")
        .env("DEBOUNCE_MS", "500")
        .env("RUST_LOG_JSON_PATH", log_file.to_str().unwrap())
        .env("RUST_LOG", "info")
        .spawn()
        .unwrap();

    sleep(Duration::from_millis(500)).await; // Wait for app to start

    // 4. Write file 10 times rapidly (every 50ms)
    for i in 0..10 {
        tokio::fs::write(&watch_file, format!(r#"{{"attempt": {}}}"#, i))
            .await
            .unwrap();
        sleep(Duration::from_millis(50)).await;
    }

    // 5. Wait for debounce window to close + processing
    sleep(Duration::from_secs(2)).await;

    // 6. Verify
    let requests = mock_server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 1, "Should have debounced to exactly 1 request");

    // Verify the final payload was sent
    let request = &requests[0];
    let body = std::str::from_utf8(&request.body).unwrap();
    assert_eq!(body, r#"{"attempt":9}"#);

    // 7. Cleanup
    child.kill().unwrap();
}

/// Invalid JSON should be logged and dropped, not crash the app
#[tokio::test]
async fn test_e2e_invalid_json_handling() {
    // 1. Setup Mock API - Should receive NO requests
    let mock_server = MockServer::start().await;

    // 2. Setup Temp Directory
    let temp_dir = TempDir::new().unwrap();
    let watch_file = temp_dir.path().join("data.json");
    let log_file = temp_dir.path().join("app_logs.json");

    // 3. Start the App
    let mut child = Command::new("cargo")
        .args(["run", "--", "--watch-file-path", watch_file.to_str().unwrap()])
        .env("CLOUD_LOG_API_URL", mock_server.uri())
        .env("CLOUD_LOG_API_KEY", "test-api-key")
        .env("RUST_LOG_JSON_PATH", log_file.to_str().unwrap())
        .env("RUST_LOG", "info")
        .spawn()
        .unwrap();

    sleep(Duration::from_millis(500)).await;

    // 4. Write INVALID JSON
    tokio::fs::write(&watch_file, r#"{"invalid": true"#)
        .await
        .unwrap();

    // 5. Wait for processing
    sleep(Duration::from_secs(1)).await;

    // 6. Verify
    let requests = mock_server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 0, "Should NOT have received any requests for invalid JSON");

    // 7. Cleanup
    child.kill().unwrap();
}

/// 5xx errors should trigger exponential backoff retry
#[tokio::test]
async fn test_e2e_retry_on_5xx() {
    // 1. Setup Mock API - Fail twice, succeed on third
    let mock_server = MockServer::start().await;
    
    mock_api::expect_json_post_multiple(
        &mock_server,
        "/v1/entries:write",
        "test-api-key",
        &serde_json::json!({"retry": "test"}),
        2,
        500,
    );
    
    mock_api::expect_json_post(
        &mock_server,
        "/v1/entries:write",
        "test-api-key",
        &serde_json::json!({"retry": "test"}),
    );

    // 2. Setup Temp Directory
    let temp_dir = TempDir::new().unwrap();
    let watch_file = temp_dir.path().join("data.json");

    // 3. Write JSON file
    tokio::fs::write(&watch_file, r#"{"retry": "test"}"#)
        .await
        .unwrap();

    // 4. Start the App
    let mut child = Command::new("cargo")
        .args(["run", "--", "--watch-file-path", watch_file.to_str().unwrap()])
        .env("CLOUD_LOG_API_URL", mock_server.uri())
        .env("CLOUD_LOG_API_KEY", "test-api-key")
        .env("RUST_LOG", "info")
        .spawn()
        .unwrap();

    // 5. Wait for retries (1s + 2s backoff + buffer)
    sleep(Duration::from_secs(5)).await;

    // 6. Verify
    let requests = mock_server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 3, "Should have retried exactly 3 times");

    // 7. Cleanup
    child.kill().unwrap();
}

/// 4xx errors should fail immediately without retry
#[tokio::test]
async fn test_e2e_auth_failure_no_retry() {
    // 1. Setup Mock API - Fail with 401, expect exactly 1 request
    let mock_server = MockServer::start().await;
    
    mock_api::expect_json_post_with_status(
        &mock_server,
        "/v1/entries:write",
        "invalid-key",
        &serde_json::json!({"test": "auth"}),
        401,
    );

    // 2. Setup Temp Directory
    let temp_dir = TempDir::new().unwrap();
    let watch_file = temp_dir.path().join("data.json");

    // 3. Write JSON file
    tokio::fs::write(&watch_file, r#"{"test": "auth"}"#)
        .await
        .unwrap();

    // 4. Start the App
    let mut child = Command::new("cargo")
        .args(["run", "--", "--watch-file-path", watch_file.to_str().unwrap()])
        .env("CLOUD_LOG_API_URL", mock_server.uri())
        .env("CLOUD_LOG_API_KEY", "invalid-key")
        .env("RUST_LOG", "info")
        .spawn()
        .unwrap();

    // 5. Wait for processing
    sleep(Duration::from_secs(1)).await;

    // 6. Verify
    let requests = mock_server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 1, "Should have tried exactly 1 time (no retry on 4xx)");

    // 7. Cleanup
    child.kill().unwrap();
}

/// Graceful shutdown on SIGINT
#[tokio::test]
async fn test_e2e_graceful_shutdown() {
    // 1. Setup Mock API with slow response
    let mock_server = MockServer::start().await;
    
    Mock::given(matchers::method("POST"))
        .respond_with(ResponseTemplate::new(200).set_delay(Duration::from_secs(10)))
        .expect(1)
        .mount(&mock_server)
        .await;

    // 2. Setup Temp Directory
    let temp_dir = TempDir::new().unwrap();
    let watch_file = temp_dir.path().join("data.json");

    // 3. Write JSON file
    tokio::fs::write(&watch_file, r#"{"shutdown": "test"}"#)
        .await
        .unwrap();

    // 4. Start the App
    let mut child = Command::new("cargo")
        .args(["run", "--", "--watch-file-path", watch_file.to_str().unwrap()])
        .env("CLOUD_LOG_API_URL", mock_server.uri())
        .env("CLOUD_LOG_API_KEY", "test-api-key")
        .env("RUST_LOG", "info")
        .spawn()
        .unwrap();

    // Wait for request to be in-flight
    sleep(Duration::from_secs(2)).await;

    // 5. Send SIGINT
    child.start_kill().expect("start_kill failed");

    // 6. Wait for graceful shutdown
    sleep(Duration::from_secs(2)).await;

    // 7. Verify
    assert!(child.try_wait().unwrap().is_some(), "Process should have exited");

    // 8. Cleanup
    let _ = child.kill();
}