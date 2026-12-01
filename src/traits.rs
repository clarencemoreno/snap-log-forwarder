use std::path::PathBuf;

/// File system trait for dependency injection and mocking
#[cfg_attr(test, mockall::automock)]
#[async_trait::async_trait]
pub trait FileSystem: Send + Sync {
    async fn read_to_bytes(&self, path: &PathBuf) -> Result<Vec<u8>, std::io::Error>;
}
