use std::path::PathBuf;
use notify::{EventKind, RecommendedWatcher, Watcher};
use tokio::sync::mpsc;
use tracing::{info, warn};
use crate::config::Config;
use crate::error::AppError;

/// Start the file watcher
pub async fn start_watcher(
    config: Config,
    tx: mpsc::Sender<PathBuf>,
) -> Result<RecommendedWatcher, AppError> {
    let watch_path = PathBuf::from(&config.watch_path);
    let watch_parent = watch_path.parent().unwrap_or(&watch_path).to_path_buf();
    let target_filename = watch_path.file_name().unwrap_or_default().to_os_string();

    // Create a recommended watcher directly without debouncing for now
    let mut watcher = RecommendedWatcher::new(move |res: notify::Result<notify::Event>| {
        if let Ok(event) = res {
            // Only process write events
            match event.kind {
                EventKind::Modify(_) | EventKind::Create(_) => {
                    for path in event.paths {
                        let filename = path.file_name().unwrap_or_default();
                        if filename == target_filename {
                            info!("File event detected: {:?}", path);
                            // Use blocking_send since we're in a sync callback
                            let _ = tx.blocking_send(path.clone());
                        }
                    }
                }
                _ => {
                    warn!("Ignoring non-write event: {:?}", event.kind);
                }
            }
        }
    }, notify::Config::default())?;

    watcher.watch(&watch_parent, notify::RecursiveMode::NonRecursive)?;

    info!("Started watching directory: {:?}", watch_parent);

    // Return the watcher so it stays alive
    Ok(watcher)
}
