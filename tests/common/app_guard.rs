// App Guard Pattern for E2E Testing
//
// This module provides a RAII-style guard for managing the snap-log-forwarder
// application lifecycle. When the guard is dropped, the child process is
// automatically terminated, ensuring cleanup even on test failures.

use std::process::{Child, Command, Stdio};
use std::fs;
use std::path::Path;
use std::time::Duration;

/// Guard that manages the snap-log-forwarder application lifecycle
pub struct AppGuard {
    child: Child,
}

impl AppGuard {
    /// Spawn the snap-log-forwarder app with the given arguments and optional environment variables
    ///
    /// # Arguments
    /// * `args` - Command line arguments to pass to the app
    /// * `env` - Optional environment variables as (key, value) pairs
    ///
    /// # Panics
    /// Panics if the app fails to spawn or build
    pub async fn spawn_with_env(args: &[&str], env: &[(&str, &str)]) -> Self {
        // Build the app first
        let build_status = Command::new("cargo")
            .args(["build", "--release"])
            .status()
            .expect("Failed to build snap-log-forwarder");
        
        if !build_status.success() {
            panic!("Failed to build snap-log-forwarder");
        }

        // Spawn the app
        let mut command = Command::new("./target/release/snap-log-forwarder");
        command
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        
        for (key, value) in env {
            command.env(key, value);
        }

        let child = command
            .spawn()
            .expect("Failed to spawn snap-log-forwarder");

        // Give the app time to start up and initialize watchers
        tokio::time::sleep(Duration::from_millis(500)).await;

        AppGuard { child }
    }

    /// Spawn the snap-log-forwarder app with the given arguments (no custom env)
    pub async fn spawn(args: &[&str]) -> Self {
        Self::spawn_with_env(args, &[]).await
    }

    /// Write content to a file (convenience method for testing)
    pub fn write_file(&self, path: &Path, content: &str) {
        fs::write(path, content).expect("Failed to write test file");
    }

    /// Wait for a specified duration (convenience method)
    pub async fn wait(&self, duration: Duration) {
        tokio::time::sleep(duration).await;
    }

    /// Get a reference to the child process
    pub fn child(&self) -> &Child {
        &self.child
    }
}

impl Drop for AppGuard {
    fn drop(&mut self) {
        // Terminate the child process when guard is dropped
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// Builder-style API for creating an AppGuard with more configuration options
pub struct AppBuilder {
    watch_path: Option<String>,
    api_url: Option<String>,
    api_key: Option<String>,
    debounce_ms: Option<u64>,
    max_retries: Option<u32>,
    log_json_path: Option<String>,
    other_args: Vec<String>,
}

impl AppBuilder {
    /// Create a new AppBuilder
    pub fn new() -> Self {
        Self {
            watch_path: None,
            api_url: None,
            api_key: None,
            debounce_ms: None,
            max_retries: None,
            log_json_path: None,
            other_args: Vec::new(),
        }
    }

    /// Set the watch path
    pub fn watch_path(mut self, path: &str) -> Self {
        self.watch_path = Some(path.to_string());
        self
    }

    /// Set the API URL
    pub fn api_url(mut self, url: &str) -> Self {
        self.api_url = Some(url.to_string());
        self
    }

    /// Set the API key
    pub fn api_key(mut self, key: &str) -> Self {
        self.api_key = Some(key.to_string());
        self
    }

    /// Set debounce delay in milliseconds
    pub fn debounce_ms(mut self, ms: u64) -> Self {
        self.debounce_ms = Some(ms);
        self
    }

    /// Set max retries
    pub fn max_retries(mut self, retries: u32) -> Self {
        self.max_retries = Some(retries);
        self
    }

    /// Set JSON log file path
    pub fn log_json_path(mut self, path: &str) -> Self {
        self.log_json_path = Some(path.to_string());
        self
    }

    /// Add arbitrary additional arguments
    pub fn arg(mut self, arg: &str) -> Self {
        self.other_args.push(arg.to_string());
        self
    }

    /// Build and spawn the app
    pub async fn spawn(self) -> AppGuard {
        let mut args: Vec<String> = Vec::new();

        if let Some(ref watch_path) = self.watch_path {
            args.push("--watch-path".to_string());
            args.push(watch_path.clone());
        }

        if let Some(ref api_url) = self.api_url {
            args.push("--api-url".to_string());
            args.push(api_url.clone());
        }

        if let Some(ref api_key) = self.api_key {
            args.push("--api-key".to_string());
            args.push(api_key.clone());
        }

        if let Some(debounce_ms) = self.debounce_ms {
            args.push("--debounce-ms".to_string());
            args.push(debounce_ms.to_string());
        }

        if let Some(max_retries) = self.max_retries {
            args.push("--max-retries".to_string());
            args.push(max_retries.to_string());
        }

        for arg in self.other_args {
            args.push(arg);
        }

        let args_ref: Vec<&str> = args.iter().map(|s| s.as_str()).collect();
        AppGuard::spawn(&args_ref).await
    }
}

impl Default for AppBuilder {
    fn default() -> Self {
        Self::new()
    }
}
