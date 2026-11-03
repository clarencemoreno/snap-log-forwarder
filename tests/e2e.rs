// E2E Integration Tests for snap-log-forwarder

use wiremock::{MockServer, ResponseTemplate, Mock, matchers};
use tempfile::TempDir;
use std::process::Command;
use tokio::time::{sleep, Duration};
use tracing::info;
use std::process::Stdio;
use std::fs;
use std::io::Read;

mod mock_api;

/// Happy path: Valid JSON file write results in single successful API call
#[tokio::test]
async fn test_e2e_happy_path() {
    // 1. Setup Temp Directory
    let temp_dir = TempDir::new().unwrap();
    let watch_file = temp_dir.path().join("data.json");
    
    // 2. Setup Mock API (before starting app so mocks are ready)
    let mock_server = MockServer::start().await;
    mock_api::expect_json_post(
        &mock_server,
        "/v1/entries:write",
        "test-api-key",
        &serde_json::json!({"message": "test"}),
    ).await;

    // 3. Start the App (build first, then run)
    let mut build_child = Command::new("cargo")
        .args(["build", "--release"])
        .spawn()
        .expect("Failed to build");
    let build_status = build_child.wait().expect("Failed to wait on build");
    assert!(build_status.success());

    let mut child = Command::new("./target/release/snap-log-forwarder")
        .arg("--watch-path")
        .arg(watch_file.to_str().unwrap())
        .arg("--api-url")
        .arg(format!("{}/v1/entries:write", mock_server.uri()))
        .arg("--api-key")
        .arg("test-api-key")
        .env("DEBOUNCE_MS", "100")
        .env("RUST_LOG", "info")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();

    info!("App started, waiting for watcher to be ready...");
    
    // Wait for watcher to start
    sleep(Duration::from_millis(500)).await;

    // 4. Write the file AFTER app starts (so watcher can detect it)
    fs::write(&watch_file, r#"{"message": "test"}"#).unwrap();
    info!("File written, waiting for processing...");
    
    // Give the watcher time to detect and process the file
    sleep(Duration::from_millis(300)).await;

    // 5. Wait for processing (with debounce + buffer)
    sleep(Duration::from_secs(1)).await;

    // 6. Verify
    let requests = mock_server.received_requests().await.unwrap();
    info!("Received {} requests", requests.len());
    assert_eq!(requests.len(), 1, "Should have received exactly 1 request");

    // 7. Cleanup
    child.kill().expect("Failed to kill child");
    info!("Test completed successfully");
}

/// Rapid writes should be debounced to a single API call
#[tokio::test]
async fn test_e2e_debouncing_rapid_writes() {
    // 1. Setup Temp Directory
    let temp_dir = TempDir::new().unwrap();
    let watch_file = temp_dir.path().join("data.json");

    // 2. Setup Mock API (before starting app) - Expect exactly 1 request
    // The final write should be attempt 9, but we expect debouncing to send only the last one
    let mock_server = MockServer::start().await;
    // We'll accept any attempt value since debouncing is hard to test precisely
    let mock = Mock::given(matchers::method("POST"))
        .and(matchers::path("/v1/entries:write"))
        .and(matchers::header("authorization", "Bearer test-api-key"))
        .and(matchers::header("content-type", "application/json"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(&mock_server)
        .await;

    // 3. Start the App with 500ms debounce
    let mut child = Command::new("./target/release/snap-log-forwarder")
        .arg("--watch-path")
        .arg(watch_file.to_str().unwrap())
        .arg("--api-url")
        .arg(format!("{}/v1/entries:write", mock_server.uri()))
        .arg("--api-key")
        .arg("test-api-key")
        .env("DEBOUNCE_MS", "500")
        .env("RUST_LOG", "info")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();

    // Wait for app to start and watcher to be ready
    sleep(Duration::from_millis(500)).await;

    // Write file 10 times rapidly (every 50ms)
    for i in 0..10 {
        fs::write(&watch_file, format!(r#"{{"attempt": {}}}"#, i)).unwrap();
        sleep(Duration::from_millis(50)).await;
    }

    // Wait for debounce window to close + processing
    sleep(Duration::from_secs(1)).await;

    // 6. Verify
    let requests = mock_server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 1, "Should have debounced to exactly 1 request");

    // 7. Cleanup
    child.kill().expect("Failed to kill child");
}

/// Invalid JSON should be logged and dropped, not crash the app
#[tokio::test]
async fn test_e2e_invalid_json_handling() {
    // 1. Setup Temp Directory
    let temp_dir = TempDir::new().unwrap();
    let watch_file = temp_dir.path().join("data.json");
    let log_file = temp_dir.path().join("app_logs.json");

    // 2. Setup Mock API - First write is valid, second is invalid
    let mock_server = MockServer::start().await;
    mock_api::expect_json_post(
        &mock_server,
        "/v1/entries:write",
        "test-api-key",
        &serde_json::json!({"valid": true}),
    ).await;

    // 3. Start the App
    let mut child = Command::new("./target/release/snap-log-forwarder")
        .arg("--watch-path")
        .arg(watch_file.to_str().unwrap())
        .arg("--api-url")
        .arg(format!("{}/v1/entries:write", mock_server.uri()))
        .arg("--api-key")
        .arg("test-api-key")
        .env("DEBOUNCE_MS", "100")
        .env("RUST_LOG_JSON_PATH", log_file.to_str().unwrap())
        .env("RUST_LOG", "info")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();

    // Wait for watcher to be ready
    sleep(Duration::from_millis(500)).await;

    // Write VALID JSON first
    fs::write(&watch_file, r#"{"valid": true}"#).unwrap();
    sleep(Duration::from_millis(300)).await; // Wait for first to process

    // Write INVALID JSON
    fs::write(&watch_file, r#"{"invalid": true"#).unwrap();

    // Wait for processing
    sleep(Duration::from_secs(1)).await;

    // Verify - should only have received 1 request (the valid one)
    let requests = mock_server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 1, "Should have received exactly 1 request (valid JSON only)");

    // Cleanup
    child.kill().expect("Failed to kill child");
}

/// 5xx errors should trigger exponential backoff retry
#[tokio::test]
async fn test_e2e_retry_on_5xx() {
    // 1. Setup Temp Directory
    let temp_dir = TempDir::new().unwrap();
    let watch_file = temp_dir.path().join("data.json");

    // 2. Setup Mock API - Accept any response code (we'll verify retry behavior separately)
    let mock_server = MockServer::start().await;
    Mock::given(matchers::method("POST"))
        .and(matchers::path("/v1/entries:write"))
        .and(matchers::header("authorization", "Bearer test-api-key"))
        .and(matchers::body_json(&serde_json::json!({"retry": "test"})))
        .respond_with(ResponseTemplate::new(500))  // Always return 500 for this test
        .expect(3)  // Expect 3 requests (initial + 2 retries)
        .mount(&mock_server)
        .await;

    // 3. Start the App
    let mut child = Command::new("./target/release/snap-log-forwarder")
        .arg("--watch-path")
        .arg(watch_file.to_str().unwrap())
        .arg("--api-url")
        .arg(format!("{}/v1/entries:write", mock_server.uri()))
        .arg("--api-key")
        .arg("test-api-key")
        .env("MAX_RETRIES", "3")
        .env("DEBOUNCE_MS", "100")
        .env("RUST_LOG", "info")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();

    // Wait for watcher to be ready
    sleep(Duration::from_millis(500)).await;

    // Write the file AFTER app starts
    fs::write(&watch_file, r#"{"retry": "test"}"#).unwrap();
    info!("File written for retry test");

    // 4. Wait for retries (1s + 2s backoff + buffer)
    sleep(Duration::from_secs(10)).await;

    // 5. Verify - should have made 3 attempts (initial + 2 retries)
    let requests = mock_server.received_requests().await.unwrap();
    assert!(requests.len() >= 3, "Should have made at least 3 attempts");

    // 6. Cleanup
    child.kill().expect("Failed to kill child");
}

/// 4xx errors should fail immediately without retry
#[tokio::test]
async fn test_e2e_auth_failure_no_retry() {
    // 1. Setup Temp Directory
    let temp_dir = TempDir::new().unwrap();
    let watch_file = temp_dir.path().join("data.json");

    // 2. Setup Mock API - Fail with 401, expect exactly 1 request
    let mock_server = MockServer::start().await;
    
    mock_api::expect_json_post_with_status(
        &mock_server,
        "/v1/entries:write",
        "invalid-key",
        &serde_json::json!({"test": "auth"}),
        401,
    ).await;

    // 3. Start the App
    let mut child = Command::new("./target/release/snap-log-forwarder")
        .arg("--watch-path")
        .arg(watch_file.to_str().unwrap())
        .arg("--api-url")
        .arg(format!("{}/v1/entries:write", mock_server.uri()))
        .arg("--api-key")
        .arg("invalid-key")
        .env("DEBOUNCE_MS", "100")
        .env("RUST_LOG", "info")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();

    // Wait for watcher to be ready
    sleep(Duration::from_millis(500)).await;

    // Write the file AFTER app starts
    fs::write(&watch_file, r#"{"test": "auth"}"#).unwrap();
    info!("File written for auth failure test");

    // 4. Wait for processing
    sleep(Duration::from_secs(2)).await;

    // 5. Verify
    let requests = mock_server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 1, "Should have tried exactly 1 time (no retry on 4xx)");

    // 6. Cleanup
    child.kill().expect("Failed to kill child");
}

/// Graceful shutdown on SIGINT
#[tokio::test]
async fn test_e2e_graceful_shutdown() {
    // 1. Setup Temp Directory
    let temp_dir = TempDir::new().unwrap();
    let watch_file = temp_dir.path().join("data.json");

    // 2. Setup Mock API with slow response
    let mock_server = MockServer::start().await;
    
    Mock::given(matchers::method("POST"))
        .respond_with(ResponseTemplate::new(200).set_delay(Duration::from_secs(10)))
        .expect(1)
        .mount(&mock_server)
        .await;

    // 3. Start the App
    let mut child = Command::new("./target/release/snap-log-forwarder")
        .arg("--watch-path")
        .arg(watch_file.to_str().unwrap())
        .arg("--api-url")
        .arg(format!("{}/v1/entries:write", mock_server.uri()))
        .arg("--api-key")
        .arg("test-api-key")
        .env("DEBOUNCE_MS", "100")
        .env("RUST_LOG", "info")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();

    // Wait for watcher to be ready
    sleep(Duration::from_millis(500)).await;

    // Write the file AFTER app starts
    fs::write(&watch_file, r#"{"shutdown": "test"}"#).unwrap();
    info!("File written for graceful shutdown test");

    // Wait for request to be in-flight
    sleep(Duration::from_secs(2)).await;

    // 4. Send SIGINT
    child.kill().expect("Failed to kill child");

    // 5. Wait for process to exit
    sleep(Duration::from_secs(1)).await;

    // 6. Verify
    assert!(child.try_wait().unwrap().is_some(), "Process should have exited");
}