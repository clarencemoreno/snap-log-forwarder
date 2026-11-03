// Mock API helper for E2E tests
use wiremock::{MockServer, ResponseTemplate, Mock, matchers};
use serde_json::Value;

/// Setup mock server with common configurations
pub async fn setup_mock_server() -> MockServer {
    MockServer::start().await
}

/// Expect a JSON POST request to the specified URL
pub async fn expect_json_post(
    mock_server: &MockServer,
    path: &str,
    api_key: &str,
    expected_payload: &Value,
) {
    let auth_value = format!("Bearer {}", api_key);
    Mock::given(matchers::method("POST"))
        .and(matchers::path(path))
        .and(matchers::header("authorization", auth_value.as_str()))
        .and(matchers::body_json(expected_payload))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(mock_server)
        .await;
}

/// Expect a JSON POST request with a specific status response
pub async fn expect_json_post_with_status(
    mock_server: &MockServer,
    path: &str,
    api_key: &str,
    expected_payload: &Value,
    status: u16,
) {
    let auth_value = format!("Bearer {}", api_key);
    Mock::given(matchers::method("POST"))
        .and(matchers::path(path))
        .and(matchers::header("authorization", auth_value.as_str()))
        .and(matchers::body_json(expected_payload))
        .respond_with(ResponseTemplate::new(status))
        .expect(1)
        .mount(mock_server)
        .await;
}

/// Expect multiple JSON POST requests with specific status
pub async fn expect_json_post_multiple(
    mock_server: &MockServer,
    path: &str,
    api_key: &str,
    expected_payload: &Value,
    count: usize,
    status: u16,
) {
    let auth_value = format!("Bearer {}", api_key);
    Mock::given(matchers::method("POST"))
        .and(matchers::path(path))
        .and(matchers::header("authorization", auth_value.as_str()))
        .and(matchers::body_json(expected_payload))
        .respond_with(ResponseTemplate::new(status))
        .expect(count as u64)
        .mount(mock_server)
        .await;
}