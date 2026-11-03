use std::path::PathBuf;
use crate::traits::FileSystem;

/// Real file system implementation
pub struct RealFileSystem;

#[async_trait::async_trait]
impl FileSystem for RealFileSystem {
    async fn read_to_bytes(&self, path: &PathBuf) -> Result<Vec<u8>, std::io::Error> {
        tokio::fs::read(path).await
    }
}
