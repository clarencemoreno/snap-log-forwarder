use std::path::PathBuf;
use serde_json::Value;
use tokio::sync::mpsc;
use tracing::{info, warn};
use crate::traits::FileSystem;
use crate::error::AppError;

/// Read and validate JSON from a file
pub async fn read_and_validate<F: FileSystem>(
    path: PathBuf,
    fs: &F,
) -> Result<Option<Value>, AppError> {
    info!("Processing file: {:?}", path);

    let bytes = match fs.read_to_bytes(&path).await {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            warn!("File not found: {:?}", path);
            return Ok(None);
        }
        Err(e) => return Err(AppError::Io(e)),
    };
    let value: Value = match serde_json::from_slice(&bytes) {
        Ok(v) => v,
        Err(e) => {
            warn!("Invalid JSON in {:?}: {}", path, e);
            return Ok(None);
        }
    };

    info!("Successfully parsed JSON from {:?}", path);
    Ok(Some(value))
}

/// Run the processor channel loop
pub async fn run_processor<F: FileSystem + Send + Sync + 'static>(
    mut rx: mpsc::Receiver<PathBuf>,
    tx: mpsc::Sender<Value>,
    fs: F,
) {
    info!("Processor started, waiting for paths...");
    while let Some(path) = rx.recv().await {
        info!("Processor received path: {:?}", path);
        match read_and_validate(path, &fs).await {
            Ok(Some(value)) => {
                info!("Processor sent value to sender");
                if tx.send(value).await.is_err() {
                    warn!("Sender channel closed, stopping processor");
                    break;
                }
            }
            Ok(None) => {
                // Invalid JSON was logged in read_and_validate, continue
                continue;
            }
            Err(e) => {
                warn!("Error processing file: {}", e);
            }
        }
    }
    info!("Processor stopped");
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::traits::MockFileSystem;

    #[tokio::test]
    async fn test_read_and_validate_success() {
        let mut mock_fs = MockFileSystem::new();
        mock_fs
            .expect_read_to_bytes()
            .returning(|_| Ok(r#"{"test": true}"#.as_bytes().to_vec()));

        let result = read_and_validate(PathBuf::from("/fake/path"), &mock_fs).await;
        assert!(result.is_ok());
        let value = result.unwrap();
        assert!(value.is_some());
        assert!(value.unwrap().get("test").is_some());
    }

    #[tokio::test]
    async fn test_read_and_validate_invalid_json() {
        let mut mock_fs = MockFileSystem::new();
        mock_fs
            .expect_read_to_bytes()
            .returning(|_| Ok(r#"{"invalid": true"#.as_bytes().to_vec()));

        let result = read_and_validate(PathBuf::from("/fake/path"), &mock_fs).await;
        assert!(result.is_ok());
        assert!(result.unwrap().is_none());
    }

    #[tokio::test]
    async fn test_read_and_validate_file_not_found() {
        let mut mock_fs = MockFileSystem::new();
        mock_fs
            .expect_read_to_bytes()
            .returning(|_| Err(std::io::Error::new(std::io::ErrorKind::NotFound, "Not found")));

        let result = read_and_validate(PathBuf::from("/fake/path"), &mock_fs).await;
        assert!(result.is_ok());
        assert!(result.unwrap().is_none());
    }
}
