mod config;
mod error;
mod fs;
mod gcl;
mod processor;
mod sender;
mod traits;
mod watcher;

use tokio::sync::mpsc;
use tracing::info;
use tracing_subscriber::{layer::SubscriberExt, util::SubscriberInitExt};

#[tokio::main]
async fn main() {
    dotenvy::dotenv().ok();
    match std::env::var("SINK_PROVIDER").as_deref() {
        Ok("gcp") => {
            tracing_subscriber::fmt()
                .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
                .init();
            if let Err(e) = gcl::run_from_env().await {
                tracing::error!("GCL forwarder stopped: {}", e);
                std::process::exit(1);
            }
            return;
        }
        Ok("aws") => {
            eprintln!("AWS sink adapter is not implemented yet");
            std::process::exit(2);
        }
        Ok(other) => {
            eprintln!("Unsupported SINK_PROVIDER: {other}");
            std::process::exit(2);
        }
        Err(_) => {}
    }

    let config = config::Config::load().expect("Failed to load configuration");

    // Initialize tracing subscriber
    let fmt_layer = tracing_subscriber::fmt::layer();

    tracing_subscriber::registry().with(fmt_layer).init();

    info!("Starting snap-log-forwarder");
    info!("Config loaded: watch_path={}", config.watch_path);
    info!("Config: api_url={}", config.api_url);
    info!("Config: debounce_ms={}", config.debounce_ms);

    // Create channels
    let (path_tx, path_rx) = mpsc::channel::<std::path::PathBuf>(100);
    let (json_tx, json_rx) = mpsc::channel::<serde_json::Value>(100);

    // Keep the watcher alive in this scope; main owns the single Ctrl+C handler.
    let _watcher = match watcher::start_watcher(config.clone(), path_tx).await {
        Ok(watcher) => watcher,
        Err(e) => {
            tracing::error!("Watcher error: {}", e);
            std::process::exit(1);
        }
    };
    info!("Watcher started and running");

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
    tokio::signal::ctrl_c()
        .await
        .expect("Failed to listen for Ctrl+C");

    info!("Graceful shutdown initiated");
}
