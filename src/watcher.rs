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

    info!("Watcher configured: watch_path={:?}, watch_parent={:?}, target_filename={:?}", watch_path, watch_parent, target_filename);

    // Use Rayon for parallel processing if needed, or simple debounce
    use std::collections::HashSet;
    use std::sync::Mutex;
    
    // Track recently processed files to avoid duplicates
    let processed_files: std::sync::Arc<Mutex<HashSet<PathBuf>>> = std::sync::Arc::new(Mutex::new(HashSet::new()));
    let processed_files_clone = processed_files.clone();

    // Create a recommended watcher with simple duplicate filtering
    let mut watcher = RecommendedWatcher::new(move |res: notify::Result<notify::Event>| {
        if let Ok(event) = res {
            // Only process write events (create or modify)
            match event.kind {
                EventKind::Modify(_) | EventKind::Create(_) => {
                    for path in event.paths.clone() {
                        let filename = path.file_name().unwrap_or_default();
                        if filename == target_filename {
                            // Check if we've processed this file recently
                            let mut processed = processed_files_clone.lock().unwrap();
                            if processed.contains(&path) {
                                info!("Skipping duplicate file event: {:?}", path);
                                continue;
                            }
                            processed.insert(path.clone());
                            // Remove old entries (keep last 100)
                            if processed.len() > 100 {
                                let mut items: Vec<_> = processed.iter().cloned().collect();
                                items.sort_by_key(|p| std::fs::metadata(p).map(|m| m.modified().unwrap_or(std::time::SystemTime::now())).unwrap_or(std::time::SystemTime::now()));
                                for old_path in items.iter().take(items.len() - 50) {
                                    processed.remove(old_path);
                                }
                            }
                            drop(processed);
                            
                            info!("File event detected: {:?}", path);
                            // Use blocking_send since we're in a sync callback
                            let _ = tx.blocking_send(path.clone());
                        }
                    }
                }
                _ => {
                    info!("Ignoring non-write event: {:?}", event.kind);
                }
            }
        }
    }, notify::Config::default())?;

    watcher.watch(&watch_parent, notify::RecursiveMode::NonRecursive)?;

    info!("Started watching directory: {:?}", watch_parent);

    // Return the watcher so it stays alive
    Ok(watcher)
}
