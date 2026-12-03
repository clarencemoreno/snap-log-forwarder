use std::{
    fs,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    },
    time::Duration,
};

use nix::{
    sys::signal::{kill, Signal},
    unistd::Pid,
};
use serde_json::{json, Value};
use tempfile::TempDir;
use tokio::time::sleep;
use wiremock::{matchers, Mock, MockServer, ResponseTemplate};

struct App(Child);

impl App {
    fn start(
        dir: &TempDir,
        server: &MockServer,
        files: &[&Path],
        checkpoint: &Path,
        extra: &[(&str, &str)],
    ) -> Self {
        let paths = files
            .iter()
            .map(|p| p.display().to_string())
            .collect::<Vec<_>>()
            .join(",");
        let mut command = Command::new(env!("CARGO_BIN_EXE_snap-log-forwarder"));
        command
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", dir.path())
            .env("SINK_PROVIDER", "gcp")
            .env("SOURCE_PATHS", paths)
            .env("GCL_PROJECT_ID", "test-project")
            .env("GCL_ENDPOINT", server.uri())
            .env("GCL_LOG_NAME", "titan-diagnostics")
            .env("GCL_RESOURCE_TYPE", "global")
            .env("TOKEN_SOURCE_URL", format!("{}/token", server.uri()))
            .env("TOKEN_TTL_SKEW_SECS", "1")
            .env("GCL_BATCH_MAX_ENTRIES", "100")
            .env("GCL_BATCH_MAX_BYTES", "262144")
            .env("GCL_BATCH_FLUSH_MS", "80")
            .env("POLL_INTERVAL_MS", "20")
            .env("MAX_LINE_BYTES", "131072")
            .env("MAX_RETRIES", "2")
            .env("CHECKPOINT_PATH", checkpoint)
            .env("STARTUP_POLICY", "backfill")
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        for (key, value) in extra {
            command.env(key, value);
        }
        Self(command.spawn().expect("spawn GCL simulation binary"))
    }

    async fn stop(mut self) {
        let pid = Pid::from_raw(self.0.id() as i32);
        let _ = kill(pid, Signal::SIGINT);
        for _ in 0..100 {
            if self.0.try_wait().unwrap().is_some() {
                return;
            }
            sleep(Duration::from_millis(20)).await;
        }
        let _ = self.0.kill();
        panic!("GCL simulation process did not stop cleanly on SIGINT");
    }
}

impl Drop for App {
    fn drop(&mut self) {
        if self.0.try_wait().ok().flatten().is_none() {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
}

async fn install_token_mock(server: &MockServer, ttl: u64) {
    Mock::given(matchers::method("POST"))
        .and(matchers::path("/token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "access_token": "simulated-access-token",
            "expires_in": ttl,
            "token_type": "Bearer"
        })))
        .mount(server)
        .await;
}

async fn install_rotating_token_mock(server: &MockServer, ttl: u64) -> Arc<AtomicUsize> {
    let fetches = Arc::new(AtomicUsize::new(0));
    let counter = fetches.clone();
    Mock::given(matchers::method("POST"))
        .and(matchers::path("/token"))
        .respond_with(move |_request: &wiremock::Request| {
            let token = if counter.fetch_add(1, Ordering::SeqCst) == 0 {
                "token-1"
            } else {
                "token-2"
            };
            ResponseTemplate::new(200)
                .set_body_json(json!({"access_token":token,"expires_in":ttl,"token_type":"Bearer"}))
        })
        .mount(server)
        .await;
    fetches
}

async fn install_sink_mock(server: &MockServer, status: u16) {
    Mock::given(matchers::method("POST"))
        .and(matchers::path("/v2/entries:write"))
        .and(matchers::header(
            "authorization",
            "Bearer simulated-access-token",
        ))
        .respond_with(ResponseTemplate::new(status))
        .mount(server)
        .await;
}

async fn wait_for_requests(server: &MockServer, minimum: usize) -> Vec<wiremock::Request> {
    for _ in 0..150 {
        let requests = server.received_requests().await.unwrap_or_default();
        if requests
            .iter()
            .filter(|r| r.url.path() == "/v2/entries:write")
            .count()
            >= minimum
        {
            return requests;
        }
        sleep(Duration::from_millis(20)).await;
    }
    server.received_requests().await.unwrap_or_default()
}

fn api_requests(requests: &[wiremock::Request]) -> Vec<(Vec<Value>, String)> {
    requests
        .iter()
        .filter(|r| r.url.path() == "/v2/entries:write")
        .map(|r| {
            let body: Value = serde_json::from_slice(&r.body).unwrap();
            let entries = body["entries"].as_array().unwrap().clone();
            let auth = r
                .headers
                .iter()
                .find(|(name, _)| name.as_str() == "authorization")
                .unwrap()
                .1
                .iter()
                .next()
                .unwrap()
                .to_string();
            (entries, auth)
        })
        .collect()
}

fn source_files(dir: &TempDir) -> (PathBuf, PathBuf, PathBuf) {
    (
        dir.path().join("events.jsonl"),
        dir.path().join("application.jsonl"),
        dir.path().join("checkpoints.json"),
    )
}

#[tokio::test]
async fn gcl_e2e_two_jsonl_sources_map_and_batch_with_source_timestamps() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    fs::write(&events, "{\"event_type\":\"runtime_started\",\"timestamp_utc\":\"2026-12-01T09:18:03.584Z\",\"schema_version\":4}\n").unwrap();
    fs::write(&application, "{\"event_type\":\"runtime_completed\",\"timestamp_utc\":\"2026-12-01T09:19:18.569Z\",\"level\":\"info\"}\n").unwrap();
    let server = MockServer::start().await;
    install_token_mock(&server, 3600).await;
    install_sink_mock(&server, 200).await;

    let app = App::start(&dir, &server, &[&events, &application], &checkpoint, &[]);
    let requests = wait_for_requests(&server, 1).await;
    let calls = api_requests(&requests);
    assert_eq!(calls.len(), 1, "the two input records should share a batch");
    assert_eq!(calls[0].0.len(), 2);
    assert!(calls[0]
        .0
        .iter()
        .all(|entry| entry["logName"] == "projects/test-project/logs/titan-diagnostics"));
    assert!(calls[0]
        .0
        .iter()
        .all(|entry| entry["resource"]["type"] == "global"));
    assert!(calls[0]
        .0
        .iter()
        .any(|entry| entry["timestamp"] == "2026-12-01T09:18:03.584Z"));
    assert!(calls[0]
        .0
        .iter()
        .any(|entry| entry["timestamp"] == "2026-12-01T09:19:18.569Z"));
    assert!(calls[0]
        .0
        .iter()
        .all(|entry| entry["resource"]["labels"]["project_id"] == "test-project"));
    assert!(calls[0]
        .0
        .iter()
        .any(|entry| entry["labels"]["source"] == "events.jsonl"));
    assert!(calls[0]
        .0
        .iter()
        .any(|entry| entry["labels"]["source"] == "application.jsonl"));
    assert_eq!(calls[0].1, "Bearer simulated-access-token");
    app.stop().await;
}

#[tokio::test]
async fn gcl_e2e_gce_metadata_token_is_used_for_logging_write() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    fs::write(&events, "{\"event_type\":\"metadata_auth_smoke\"}\n").unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    Mock::given(matchers::method("GET"))
        .and(matchers::path("/metadata/token"))
        .and(matchers::header("Metadata-Flavor", "Google"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "access_token": "gce-metadata-access-token",
            "expires_in": 3600,
            "token_type": "Bearer"
        })))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(matchers::method("POST"))
        .and(matchers::path("/v2/entries:write"))
        .and(matchers::header(
            "authorization",
            "Bearer gce-metadata-access-token",
        ))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(&server)
        .await;
    let metadata_url = format!("{}/metadata/token", server.uri());
    let app = App::start(
        &dir,
        &server,
        &[&events, &application],
        &checkpoint,
        &[
            ("TOKEN_SOURCE_URL", ""),
            ("GCE_METADATA_TOKEN_URL", metadata_url.as_str()),
        ],
    );

    let requests = wait_for_requests(&server, 1).await;
    let metadata = requests
        .iter()
        .find(|request| request.url.path() == "/metadata/token")
        .expect("metadata request was made");
    assert_eq!(metadata.method.to_string(), "GET");
    assert!(metadata.body.is_empty());
    assert!(metadata.headers.iter().any(|(name, values)| {
        name.as_str() == "metadata-flavor"
            && values.iter().any(|value| value == "Google")
    }));
    assert_eq!(api_requests(&requests).len(), 1);
    app.stop().await;
    server.verify().await;
}

#[tokio::test]
async fn gcl_e2e_partial_line_and_malformed_record_do_not_block_later_records() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    fs::write(&events, b"{\"broken\":}\n{\"event\":\"partial\"").unwrap();
    fs::write(&application, b"").unwrap();
    let server = MockServer::start().await;
    install_token_mock(&server, 3600).await;
    install_sink_mock(&server, 200).await;
    let app = App::start(&dir, &server, &[&events, &application], &checkpoint, &[]);
    sleep(Duration::from_millis(180)).await;
    assert!(api_requests(&server.received_requests().await.unwrap_or_default()).is_empty());
    use std::io::Write;
    fs::OpenOptions::new()
        .append(true)
        .open(&events)
        .unwrap()
        .write_all(b"}\n{\"event\":\"after\"}\n")
        .unwrap();
    let requests = wait_for_requests(&server, 1).await;
    let entries = api_requests(&requests)
        .into_iter()
        .flat_map(|(entries, _)| entries)
        .collect::<Vec<_>>();
    assert_eq!(entries.len(), 2);
    assert!(entries
        .iter()
        .any(|e| e["jsonPayload"]["event"] == "partial"));
    assert!(entries.iter().any(|e| e["jsonPayload"]["event"] == "after"));
    app.stop().await;
}

#[tokio::test]
async fn gcl_e2e_checkpoint_prevents_resending_acknowledged_records_after_restart() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    fs::write(&events, "{\"event\":\"first\"}\n").unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    install_token_mock(&server, 3600).await;
    install_sink_mock(&server, 200).await;
    let app = App::start(&dir, &server, &[&events, &application], &checkpoint, &[]);
    let first = wait_for_requests(&server, 1).await;
    assert_eq!(
        api_requests(&first)[0].0[0]["jsonPayload"]["event"],
        "first"
    );
    app.stop().await;

    let app = App::start(&dir, &server, &[&events, &application], &checkpoint, &[]);
    sleep(Duration::from_millis(220)).await;
    assert_eq!(
        api_requests(&server.received_requests().await.unwrap_or_default()).len(),
        1
    );
    use std::io::Write;
    fs::OpenOptions::new()
        .append(true)
        .open(&events)
        .unwrap()
        .write_all(b"{\"event\":\"second\"}\n")
        .unwrap();
    let requests = wait_for_requests(&server, 2).await;
    assert_eq!(api_requests(&requests).len(), 2);
    assert_eq!(
        api_requests(&requests)[1].0[0]["jsonPayload"]["event"],
        "second"
    );
    app.stop().await;
}

#[tokio::test]
async fn gcl_e2e_five_xx_retries_same_batch_before_checkpointing() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    fs::write(&events, "{\"event\":\"retry-me\"}\n").unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    install_token_mock(&server, 3600).await;
    Mock::given(matchers::method("POST"))
        .and(matchers::path("/v2/entries:write"))
        .respond_with(ResponseTemplate::new(500))
        .up_to_n_times(2)
        .mount(&server)
        .await;
    install_sink_mock(&server, 200).await;
    let app = App::start(&dir, &server, &[&events, &application], &checkpoint, &[]);
    let requests = wait_for_requests(&server, 3).await;
    let calls = api_requests(&requests);
    assert_eq!(calls.len(), 3);
    assert!(calls
        .iter()
        .all(|(entries, _)| entries[0]["jsonPayload"]["event"] == "retry-me"));
    app.stop().await;
}

#[tokio::test]
async fn gcl_e2e_token_expiry_refreshes_before_second_write() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    fs::write(&events, "{\"event\":\"first\"}\n").unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    install_token_mock(&server, 3).await;
    install_sink_mock(&server, 200).await;
    let app = App::start(&dir, &server, &[&events, &application], &checkpoint, &[]);
    wait_for_requests(&server, 1).await;
    sleep(Duration::from_secs(3)).await;
    use std::io::Write;
    fs::OpenOptions::new()
        .append(true)
        .open(&events)
        .unwrap()
        .write_all(b"{\"event\":\"second\"}\n")
        .unwrap();
    let requests = wait_for_requests(&server, 2).await;
    assert_eq!(api_requests(&requests).len(), 2);
    assert_eq!(
        requests.iter().filter(|r| r.url.path() == "/token").count(),
        2
    );
    app.stop().await;
}

#[tokio::test]
async fn gcl_e2e_401_invalidates_token_and_retries_batch_once() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    fs::write(&events, "{\"event\":\"refresh-me\"}\n").unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    let fetches = install_rotating_token_mock(&server, 3600).await;
    Mock::given(matchers::method("POST"))
        .and(matchers::path("/v2/entries:write"))
        .and(matchers::header("authorization", "Bearer token-1"))
        .respond_with(ResponseTemplate::new(401))
        .mount(&server)
        .await;
    Mock::given(matchers::method("POST"))
        .and(matchers::path("/v2/entries:write"))
        .and(matchers::header("authorization", "Bearer token-2"))
        .respond_with(ResponseTemplate::new(200))
        .mount(&server)
        .await;
    let app = App::start(&dir, &server, &[&events, &application], &checkpoint, &[]);
    let requests = wait_for_requests(&server, 2).await;
    let calls = api_requests(&requests);
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[0].1, "Bearer token-1");
    assert_eq!(calls[1].1, "Bearer token-2");
    assert_eq!(
        calls[0].0, calls[1].0,
        "401 retry must resend the same batch"
    );
    assert_eq!(fetches.load(Ordering::SeqCst), 2);
    app.stop().await;
}

#[tokio::test]
async fn gcl_e2e_persistent_401_is_bounded_and_keeps_checkpoint() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    fs::write(&events, "{\"event\":\"auth-fails\"}\n").unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    let fetches = install_rotating_token_mock(&server, 3600).await;
    Mock::given(matchers::method("POST"))
        .and(matchers::path("/v2/entries:write"))
        .respond_with(ResponseTemplate::new(401))
        .mount(&server)
        .await;
    let mut app = App::start(&dir, &server, &[&events, &application], &checkpoint, &[]);
    let requests = wait_for_requests(&server, 2).await;
    assert_eq!(api_requests(&requests).len(), 2);
    assert_eq!(fetches.load(Ordering::SeqCst), 2);
    for _ in 0..100 {
        if app.0.try_wait().unwrap().is_some() {
            break;
        }
        sleep(Duration::from_millis(20)).await;
    }
    assert!(app.0.try_wait().unwrap().is_some());
    assert!(!fs::read_to_string(checkpoint)
        .unwrap_or_default()
        .contains("auth-fails"));
}

#[tokio::test]
async fn gcl_e2e_400_fails_fast_without_advancing_checkpoint() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    fs::write(&events, "{\"event\":\"bad-request\"}\n").unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    install_token_mock(&server, 3600).await;
    install_sink_mock(&server, 400).await;
    let mut app = App::start(&dir, &server, &[&events, &application], &checkpoint, &[]);
    let requests = wait_for_requests(&server, 1).await;
    assert_eq!(api_requests(&requests).len(), 1);
    for _ in 0..100 {
        if app.0.try_wait().unwrap().is_some() {
            break;
        }
        sleep(Duration::from_millis(20)).await;
    }
    assert!(
        app.0.try_wait().unwrap().is_some(),
        "permanent GCL error should stop rather than silently checkpoint"
    );
    let state = fs::read_to_string(checkpoint).unwrap_or_else(|_| "{}".into());
    assert!(
        !state.contains("bad-request"),
        "checkpoint must not store rejected payloads"
    );
}

#[tokio::test]
async fn gcl_e2e_size_limit_splits_batches_without_loss() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    let contents = (0..150)
        .map(|n| format!("{{\"sequence\":{n}}}\n"))
        .collect::<String>();
    fs::write(&events, contents).unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    install_token_mock(&server, 3600).await;
    install_sink_mock(&server, 200).await;
    let app = App::start(
        &dir,
        &server,
        &[&events, &application],
        &checkpoint,
        &[("GCL_BATCH_MAX_ENTRIES", "100")],
    );
    let requests = wait_for_requests(&server, 2).await;
    let calls = api_requests(&requests);
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[0].0.len(), 100);
    assert_eq!(calls[1].0.len(), 50);
    let mut sequence = calls
        .iter()
        .flat_map(|(entries, _)| {
            entries
                .iter()
                .map(|e| e["jsonPayload"]["sequence"].as_u64().unwrap())
        })
        .collect::<Vec<_>>();
    sequence.sort_unstable();
    assert_eq!(sequence, (0..150).collect::<Vec<_>>());
    app.stop().await;
}

#[tokio::test]
async fn gcl_e2e_serialized_byte_limit_splits_batches_without_loss() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    let contents = (0..5)
        .map(|sequence| {
            format!(
                "{{\"sequence\":{sequence},\"padding\":\"{}\"}}\n",
                "b".repeat(1100)
            )
        })
        .collect::<String>();
    fs::write(&events, contents).unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    install_token_mock(&server, 3600).await;
    install_sink_mock(&server, 200).await;
    let mut app = App::start(
        &dir,
        &server,
        &[&events, &application],
        &checkpoint,
        &[("GCL_BATCH_MAX_BYTES", "4096")],
    );
    let requests = wait_for_entries(&server, 5).await;
    let api = requests
        .iter()
        .filter(|request| request.url.path() == "/v2/entries:write")
        .collect::<Vec<_>>();
    assert!(api.len() >= 2);
    assert!(api.iter().all(|request| request.body.len() <= 4096));
    let delivered = api_requests(&requests);
    assert_eq!(
        delivered
            .iter()
            .map(|(entries, _)| entries.len())
            .sum::<usize>(),
        5,
        "delivered sequences: {:?}; child status: {:?}",
        delivered
            .iter()
            .map(|(entries, _)| entries
                .iter()
                .map(|entry| entry["jsonPayload"]["sequence"].clone())
                .collect::<Vec<_>>())
            .collect::<Vec<_>>(),
        app.0.try_wait().unwrap(),
    );
    app.stop().await;
}

async fn wait_for_entries(server: &MockServer, total: usize) -> Vec<wiremock::Request> {
    for _ in 0..200 {
        let requests = server.received_requests().await.unwrap_or_default();
        let count = api_requests(&requests)
            .iter()
            .map(|(entries, _)| entries.len())
            .sum::<usize>();
        if count >= total {
            return requests;
        }
        sleep(Duration::from_millis(20)).await;
    }
    server.received_requests().await.unwrap_or_default()
}

#[tokio::test]
async fn gcl_e2e_shutdown_flushes_pending_batch() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    fs::write(&events, "{\"event\":\"shutdown-flush\"}\n").unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    install_token_mock(&server, 3600).await;
    install_sink_mock(&server, 200).await;
    let app = App::start(
        &dir,
        &server,
        &[&events, &application],
        &checkpoint,
        &[("GCL_BATCH_FLUSH_MS", "10000")],
    );
    sleep(Duration::from_millis(100)).await;
    app.stop().await;
    let requests = wait_for_requests(&server, 1).await;
    let calls = api_requests(&requests);
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].0[0]["jsonPayload"]["event"], "shutdown-flush");
}

#[tokio::test]
async fn gcl_e2e_file_replacement_and_truncation_restart_offsets() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    fs::write(
        &events,
        format!("{{\"event\":\"{}\"}}\n", "first-record-padding".repeat(4)),
    )
    .unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    install_token_mock(&server, 3600).await;
    install_sink_mock(&server, 200).await;
    let app = App::start(&dir, &server, &[&events, &application], &checkpoint, &[]);
    wait_for_requests(&server, 1).await;

    let replacement = dir.path().join("events.next");
    fs::write(&replacement, "{\"event\":\"rotated\"}\n").unwrap();
    fs::rename(&replacement, &events).unwrap();
    let requests = wait_for_requests(&server, 2).await;
    let entries = api_requests(&requests)
        .into_iter()
        .flat_map(|(entries, _)| entries)
        .collect::<Vec<_>>();
    let prior_id = entries
        .iter()
        .find(|e| {
            e["jsonPayload"]["event"]
                .as_str()
                .unwrap_or("")
                .starts_with("first-record")
        })
        .unwrap()["insertId"]
        .clone();
    let rotated_id = entries
        .iter()
        .find(|e| e["jsonPayload"]["event"] == "rotated")
        .unwrap()["insertId"]
        .clone();
    assert_ne!(
        prior_id, rotated_id,
        "replacement generation must have distinct insertId"
    );

    fs::write(&events, "{\"event\":\"x\"}\n").unwrap();
    let requests = wait_for_requests(&server, 3).await;
    assert!(api_requests(&requests)
        .iter()
        .flat_map(|(entries, _)| entries)
        .any(|e| e["jsonPayload"]["event"] == "x"));
    app.stop().await;
}

#[tokio::test]
async fn gcl_e2e_rotation_drains_unread_records_from_old_open_file() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    let rows = (0..2_000)
        .map(|sequence| {
            format!(
                "{{\"sequence\":{sequence},\"padding\":\"{}\"}}\n",
                "p".repeat(120)
            )
        })
        .collect::<String>();
    assert!(rows.len() > 262_144);
    fs::write(&events, rows).unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    install_token_mock(&server, 3600).await;
    install_sink_mock(&server, 200).await;
    let app = App::start(&dir, &server, &[&events, &application], &checkpoint, &[]);

    // The first scan is bounded to one chunk. Rotate while later old-file
    // records remain unread; the retained file handle must drain that tail.
    wait_for_requests(&server, 1).await;
    let replacement = dir.path().join("events.next");
    fs::write(
        &replacement,
        "{\"sequence\":2000,\"event\":\"new-generation\"}\n",
    )
    .unwrap();
    fs::rename(&replacement, &events).unwrap();
    let requests = wait_for_requests(&server, 21).await;
    let entries = api_requests(&requests)
        .into_iter()
        .flat_map(|(entries, _)| entries)
        .collect::<Vec<_>>();
    assert_eq!(entries.len(), 2_001);
    assert!(entries
        .iter()
        .any(|entry| entry["jsonPayload"]["event"] == "new-generation"));
    app.stop().await;
}

#[tokio::test]
async fn gcl_e2e_restart_keeps_discarding_oversized_record_suffix() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    fs::write(&events, format!("{{\"padding\":\"{}", "x".repeat(200))).unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    install_token_mock(&server, 3600).await;
    install_sink_mock(&server, 200).await;
    let app = App::start(
        &dir,
        &server,
        &[&events, &application],
        &checkpoint,
        &[("MAX_LINE_BYTES", "128")],
    );
    for _ in 0..100 {
        if checkpoint.exists() {
            let state: Value = serde_json::from_slice(&fs::read(&checkpoint).unwrap()).unwrap();
            if state["sources"][events.to_str().unwrap()]["discarding_oversize"] == true {
                break;
            }
        }
        sleep(Duration::from_millis(20)).await;
    }
    let state: Value = serde_json::from_slice(&fs::read(&checkpoint).unwrap()).unwrap();
    assert_eq!(
        state["sources"][events.to_str().unwrap()]["discarding_oversize"],
        true
    );
    app.stop().await;

    use std::io::Write;
    fs::OpenOptions::new()
        .append(true)
        .open(&events)
        .unwrap()
        .write_all(b"suffix\"}\n{\"event\":\"after-oversize\"}\n")
        .unwrap();
    let app = App::start(
        &dir,
        &server,
        &[&events, &application],
        &checkpoint,
        &[("MAX_LINE_BYTES", "128")],
    );
    let requests = wait_for_requests(&server, 1).await;
    let entries = api_requests(&requests)
        .into_iter()
        .flat_map(|(entries, _)| entries)
        .collect::<Vec<_>>();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0]["jsonPayload"]["event"], "after-oversize");
    app.stop().await;
}

#[tokio::test]
async fn gcl_e2e_time_limit_coalesces_records_from_both_sources() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    fs::write(&events, "").unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    install_token_mock(&server, 3600).await;
    install_sink_mock(&server, 200).await;
    let app = App::start(
        &dir,
        &server,
        &[&events, &application],
        &checkpoint,
        &[("GCL_BATCH_FLUSH_MS", "350")],
    );
    sleep(Duration::from_millis(60)).await;
    use std::io::Write;
    fs::OpenOptions::new()
        .append(true)
        .open(&events)
        .unwrap()
        .write_all(b"{\"event\":\"first\"}\n")
        .unwrap();
    sleep(Duration::from_millis(100)).await;
    fs::OpenOptions::new()
        .append(true)
        .open(&application)
        .unwrap()
        .write_all(b"{\"event\":\"second\"}\n")
        .unwrap();
    let requests = wait_for_requests(&server, 1).await;
    let calls = api_requests(&requests);
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].0.len(), 2);
    app.stop().await;
}

#[tokio::test]
async fn gcl_e2e_tail_startup_policy_skips_existing_lines_only() {
    let dir = TempDir::new().unwrap();
    let (events, application, checkpoint) = source_files(&dir);
    fs::write(&events, "{\"event\":\"before-start\"}\n").unwrap();
    fs::write(&application, "").unwrap();
    let server = MockServer::start().await;
    install_token_mock(&server, 3600).await;
    install_sink_mock(&server, 200).await;
    let app = App::start(
        &dir,
        &server,
        &[&events, &application],
        &checkpoint,
        &[("STARTUP_POLICY", "tail")],
    );
    sleep(Duration::from_millis(160)).await;
    assert!(api_requests(&server.received_requests().await.unwrap_or_default()).is_empty());
    use std::io::Write;
    fs::OpenOptions::new()
        .append(true)
        .open(&events)
        .unwrap()
        .write_all(b"{\"event\":\"after-start\"}\n")
        .unwrap();
    let requests = wait_for_requests(&server, 1).await;
    let calls = api_requests(&requests);
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].0[0]["jsonPayload"]["event"], "after-start");
    app.stop().await;
}
