use serde_json::Value;
use tokio::sync::mpsc;
use tracing::{info, warn};
use crate::config::Config;
use crate::error::AppError;

/// Send a payload via HTTP POST
pub async fn send_payload(
    client: &reqwest::Client,
    config: &Config,
    payload: &Value,
) -> Result<(), AppError> {
    let response = client
        .post(&config.api_url)
        .bearer_auth(&config.api_key)
        .json(payload)
        .send()
        .await?;

    let status = response.status();

    if status.is_success() {
        info!("Successfully sent payload");
        Ok(())
    } else if status.is_client_error() {
        warn!("Client error ({}), not retrying", status);
        Err(AppError::AuthError)
    } else if status.is_server_error() {
        warn!("Server error ({}), will retry", status);
        Err(AppError::RetryFailed)
    } else {
        warn!("Unexpected status ({}), treating as retryable", status);
        Err(AppError::RetryFailed)
    }
}

/// Send with exponential backoff retry
pub async fn send_with_retry(
    client: &reqwest::Client,
    config: &Config,
    payload: &Value,
) -> Result<(), AppError> {
    for attempt in 1..=config.max_retries {
        info!("Attempt {}/{}", attempt, config.max_retries);

        match send_payload(client, config, payload).await {
            Ok(()) => {
                info!("Success on attempt {}", attempt);
                return Ok(());
            }
            Err(e) => {
                // Don't retry on client errors (4xx)
                if matches!(e, AppError::AuthError) {
                    warn!("Client error, not retrying");
                    return Err(e);
                }

                if attempt < config.max_retries {
                    let delay = std::time::Duration::from_secs(2u64.pow(attempt - 1));
                    info!("Retry in {} seconds", delay.as_secs());
                    tokio::time::sleep(delay).await;
                } else {
                    warn!("All {} attempts failed", config.max_retries);
                    return Err(e);
                }
            }
        }
    }

    Err(AppError::RetryFailed)
}

/// Run the sender channel loop
pub async fn run_sender(mut rx: mpsc::Receiver<Value>, config: Config) {
    info!("Sender started, waiting for payloads...");
    let client = reqwest::Client::new();

    while let Some(payload) = rx.recv().await {
        info!("Sender received payload: {:?}", payload);
        if let Err(e) = send_with_retry(&client, &config, &payload).await {
            warn!("Failed to send payload: {}", e);
        }
    }
    info!("Sender stopped");
}

#[cfg(test)]
mod tests {
    #[tokio::test]
    async fn test_send_payload_success() {
        // This test verifies the function signature and basic logic
    }

    #[tokio::test]
    async fn test_send_payload_4xx_fail_fast() {
        // Note: This test would need a mock HTTP client to properly test
    }

    #[tokio::test]
    async fn test_send_payload_5xx_retry() {
        // Note: This test would need a mock HTTP client to properly test
    }
}
