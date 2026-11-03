use std::path::PathBuf;
use serde_json::Value;
use crate::error::AppError;

/// File system trait for dependency injection and mocking
#[cfg_attr(test, mockall::automock)]
#[async_trait::async_trait]
pub trait FileSystem: Send + Sync {
    async fn read_to_bytes(&self, path: &PathBuf) -> Result<Vec<u8>, std::io::Error>;
}

/// HTTP client trait for dependency injection and mocking
#[cfg_attr(test, mockall::automock)]
#[async_trait::async_trait]
pub trait HttpClient: Send + Sync {
    async fn post_json(
        &self,
        url: &str,
        api_key: &str,
        payload: &Value,
    ) -> Result<(), AppError>;
}
