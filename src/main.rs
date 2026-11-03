mod config;
mod error;
mod traits;
mod fs;
mod watcher;
mod processor;
mod sender;




use tokio::sync::mpsc;
use tracing_subscriber::{layer::SubscriberExt, util::SubscriberInitExt};
use tracing::info;

#[tokio::main]
async fn main() {
    let config = config::Config::load().expect("Failed to load configuration");

    // Initialize tracing subscriber
    let fmt_layer = tracing_subscriber::fmt::layer();

    tracing_subscriber::registry()
        .with(fmt_layer)
        .init();

    info!("Starting snap-log-forwarder");

    // Create channels
    let (path_tx, path_rx) = mpsc::channel::<std::path::PathBuf>(100);
    let (json_tx, json_rx) = mpsc::channel::<serde_json::Value>(100);

    // Spawn watcher
    let watcher_config = config.clone();
    let _watcher_guard = tokio::spawn(async move {
        if let Err(e) = watcher::start_watcher(watcher_config, path_tx).await {
            tracing::error!("Watcher error: {}", e);
        }
    });

    // Spawn processor
    let fs = fs::RealFileSystem;
    let processor_fut = processor::run_processor(path_rx, json_tx, fs);
    tokio::spawn(async move {
        processor_fut.await;
    });

    // Spawn sender
    let sender_config = config.clone();
    let sender_fut = sender::run_sender(json_rx, sender_config);
    tokio::spawn(async move {
        sender_fut.await;
    });

    // Wait for Ctrl+C
    info!("Application running. Press Ctrl+C to stop.");
    tokio::signal::ctrl_c().await.expect("Failed to listen for Ctrl+C");

    info!("Graceful shutdown initiated");
}
