//! Offline-testable Google Cloud Logging sink and incremental JSONL tailer.
//!
//! Checkpoints are at-least-once: offsets move only after a successful GCL
//! response. A crash after remote acceptance but before checkpoint persistence
//! can replay records, identified by source path and byte offset.

mod auth;

use std::{
    collections::{BTreeMap, VecDeque},
    env,
    path::{Path, PathBuf},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::{
    fs,
    io::{AsyncReadExt, AsyncSeekExt},
    sync::watch,
    time::{Instant, MissedTickBehavior},
};
use tracing::{info, warn};

type Result<T> = std::result::Result<T, String>;

#[derive(Clone, Debug)]
struct Settings {
    sources: Vec<PathBuf>,
    checkpoint: PathBuf,
    endpoint: String,
    project_id: String,
    log_name: String,
    resource_type: String,
    resource_labels: serde_json::Map<String, Value>,
    token_skew: Duration,
    max_entries: usize,
    max_bytes: usize,
    flush_interval: Duration,
    poll_interval: Duration,
    max_line_bytes: usize,
    max_retries: u32,
    backfill: bool,
}

impl Settings {
    fn from_env() -> Result<Self> {
        dotenvy::dotenv().ok();
        let sources = env::var("SOURCE_PATHS")
            .map_err(|_| "SOURCE_PATHS must list one or more JSONL file paths".to_owned())?
            .split(',')
            .map(str::trim)
            .filter(|p| !p.is_empty())
            .map(PathBuf::from)
            .collect::<Vec<_>>();
        if sources.is_empty() {
            return Err("SOURCE_PATHS must list one or more JSONL file paths".into());
        }
        let project_id = required("GCL_PROJECT_ID")?;
        let backfill =
            env::var("STARTUP_POLICY").unwrap_or_else(|_| "backfill".into()) == "backfill";
        let resource_type = env::var("GCL_RESOURCE_TYPE").unwrap_or_else(|_| "global".into());
        let resource_labels = if resource_type == "global" {
            serde_json::Map::from_iter([("project_id".into(), json!(project_id))])
        } else {
            let raw = required("GCL_RESOURCE_LABELS_JSON")?;
            serde_json::from_str::<Value>(&raw)
                .ok()
                .and_then(|v| v.as_object().cloned())
                .ok_or_else(|| "GCL_RESOURCE_LABELS_JSON must be a JSON object".to_owned())?
        };
        let max_bytes = number("GCL_BATCH_MAX_BYTES", 512 * 1024usize)?.max(2048);
        let settings = Self {
            sources,
            checkpoint: PathBuf::from(
                env::var("CHECKPOINT_PATH").unwrap_or_else(|_| "snap-log-checkpoints.json".into()),
            ),
            endpoint: env::var("GCL_ENDPOINT")
                .unwrap_or_else(|_| "https://logging.googleapis.com".into()),
            project_id,
            log_name: env::var("GCL_LOG_NAME").unwrap_or_else(|_| "snap-log-forwarder".into()),
            resource_type,
            resource_labels,
            // Refresh hourly GCP tokens about ten minutes early by default.
            token_skew: Duration::from_secs(number("TOKEN_TTL_SKEW_SECS", 600)?),
            max_entries: number("GCL_BATCH_MAX_ENTRIES", 100usize)?.max(1),
            max_bytes,
            flush_interval: Duration::from_millis(number("GCL_BATCH_FLUSH_MS", 1000u64)?.max(1)),
            poll_interval: Duration::from_millis(number("POLL_INTERVAL_MS", 100u64)?.max(10)),
            max_line_bytes: number("MAX_LINE_BYTES", 256 * 1024usize)?
                .min(max_bytes - 1024)
                .max(128),
            max_retries: number("MAX_RETRIES", 3u32)?,
            backfill,
        };
        if !matches!(
            env::var("STARTUP_POLICY").as_deref(),
            Ok("backfill") | Ok("tail") | Err(_)
        ) {
            return Err("STARTUP_POLICY must be either 'backfill' or 'tail'".into());
        }
        Ok(settings)
    }
}

fn required(key: &str) -> Result<String> {
    env::var(key)
        .ok()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| format!("{key} is required"))
}

fn number<T: std::str::FromStr>(key: &str, default: T) -> Result<T> {
    match env::var(key) {
        Ok(value) => value
            .parse()
            .map_err(|_| format!("{key} has an invalid value")),
        Err(_) => Ok(default),
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct Checkpoints {
    sources: BTreeMap<String, SourceCheckpoint>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct SourceCheckpoint {
    offset: u64,
    #[serde(default)]
    file_id: Option<String>,
    #[serde(default)]
    discarding_oversize: bool,
}

#[derive(Clone, Debug)]
struct Record {
    source: String,
    id: String,
    payload: Value,
    timestamp: Option<String>,
}

#[derive(Clone, Debug)]
struct ScannedLine {
    source: String,
    end: u64,
    file_id: Option<String>,
    discarding_oversize: bool,
    retired_generation: bool,
    record: Option<Record>,
}

#[derive(Default)]
struct ReaderState {
    cursor: u64,
    file_id: Option<String>,
    discarding_oversize: bool,
    file: Option<fs::File>,
    retired: VecDeque<RetiredGeneration>,
}

struct RetiredGeneration {
    file: fs::File,
    cursor: u64,
    file_id: Option<String>,
    discarding_oversize: bool,
    length: u64,
}

fn source_key(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

fn file_id(metadata: &std::fs::Metadata) -> Option<String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Some(format!("{}:{}", metadata.dev(), metadata.ino()))
    }
    #[cfg(not(unix))]
    {
        metadata.created().ok().map(|time| {
            format!(
                "{}",
                time.duration_since(UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_nanos()
            )
        })
    }
}

async fn load_checkpoints(path: &Path) -> Result<Checkpoints> {
    match fs::read(path).await {
        Ok(bytes) => {
            serde_json::from_slice(&bytes).map_err(|_| "checkpoint file is invalid JSON".into())
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Checkpoints::default()),
        Err(e) => Err(format!("cannot read checkpoint file: {e}")),
    }
}

async fn save_checkpoints(path: &Path, checkpoints: &Checkpoints) -> Result<()> {
    if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent)
            .await
            .map_err(|e| format!("cannot create checkpoint directory: {e}"))?;
    }
    let temp = path.with_extension("tmp");
    let bytes =
        serde_json::to_vec(checkpoints).map_err(|_| "cannot encode checkpoints".to_owned())?;
    fs::write(&temp, bytes)
        .await
        .map_err(|e| format!("cannot write checkpoint temporary file: {e}"))?;
    fs::rename(&temp, path)
        .await
        .map_err(|e| format!("cannot atomically replace checkpoint file: {e}"))?;
    Ok(())
}

async fn scan_source(
    path: &Path,
    state: &mut ReaderState,
    max_read: usize,
    max_line: usize,
) -> Result<Vec<ScannedLine>> {
    let metadata = match fs::metadata(path).await {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            if let Some(generation) = state.retired.front_mut() {
                return scan_retired(path, generation, max_read, max_line).await;
            }
            return Ok(Vec::new());
        }
        Err(e) => return Err(format!("cannot inspect source {}: {e}", path.display())),
    };
    let current_id = file_id(&metadata);
    if state.file_id.is_some() && current_id != state.file_id {
        warn!(source = %path.display(), "source replaced; draining the previous open file generation");
        if let Some(file) = state.file.take() {
            let old_len = file
                .metadata()
                .await
                .map(|m| m.len())
                .unwrap_or(state.cursor);
            state.retired.push_back(RetiredGeneration {
                file,
                cursor: state.cursor,
                file_id: state.file_id.clone(),
                discarding_oversize: state.discarding_oversize,
                length: old_len,
            });
        }
        state.cursor = 0;
        state.discarding_oversize = false;
        state.file_id = current_id.clone();
        state.file = Some(
            fs::File::open(path)
                .await
                .map_err(|e| format!("cannot open replacement source {}: {e}", path.display()))?,
        );
    } else if metadata.len() < state.cursor {
        warn!(source = %path.display(), "source truncated; restarting from byte zero");
        state.cursor = 0;
        state.discarding_oversize = false;
        state.file = Some(
            fs::File::open(path)
                .await
                .map_err(|e| format!("cannot reopen truncated source {}: {e}", path.display()))?,
        );
        state.file_id = current_id.clone();
    } else if state.file.is_none() {
        state.file_id = current_id.clone();
        state.file = Some(
            fs::File::open(path)
                .await
                .map_err(|e| format!("cannot open source {}: {e}", path.display()))?,
        );
    }

    if let Some(generation) = state.retired.front_mut() {
        let lines = scan_retired(path, generation, max_read, max_line).await?;
        if generation.cursor >= generation.length {
            state.retired.pop_front();
        }
        if !lines.is_empty() {
            return Ok(lines);
        }
    }

    let file = state
        .file
        .as_mut()
        .expect("current source handle initialized");
    scan_handle(
        path,
        file,
        &mut state.cursor,
        state.file_id.clone(),
        &mut state.discarding_oversize,
        max_read,
        max_line,
        false,
        false,
    )
    .await
}

async fn scan_retired(
    path: &Path,
    generation: &mut RetiredGeneration,
    max_read: usize,
    max_line: usize,
) -> Result<Vec<ScannedLine>> {
    let final_chunk = generation.cursor.saturating_add(max_read as u64) >= generation.length;
    scan_handle(
        path,
        &mut generation.file,
        &mut generation.cursor,
        generation.file_id.clone(),
        &mut generation.discarding_oversize,
        max_read,
        max_line,
        true,
        final_chunk,
    )
    .await
}

async fn scan_handle(
    path: &Path,
    file: &mut fs::File,
    cursor: &mut u64,
    current_id: Option<String>,
    discarding_oversize: &mut bool,
    max_read: usize,
    max_line: usize,
    retired_generation: bool,
    final_chunk: bool,
) -> Result<Vec<ScannedLine>> {
    file.seek(std::io::SeekFrom::Start(*cursor))
        .await
        .map_err(|e| format!("cannot seek source {}: {e}", path.display()))?;
    let mut bytes = Vec::new();
    (&mut *file)
        .take(max_read as u64)
        .read_to_end(&mut bytes)
        .await
        .map_err(|e| format!("cannot read source {}: {e}", path.display()))?;
    let source = source_key(path);
    let mut lines = Vec::new();
    let mut line_start = 0usize;
    if *discarding_oversize {
        if let Some(newline) = bytes.iter().position(|byte| *byte == b'\n') {
            lines.push(ScannedLine {
                source: source.clone(),
                end: *cursor + newline as u64 + 1,
                file_id: current_id.clone(),
                discarding_oversize: false,
                retired_generation,
                record: None,
            });
            line_start = newline + 1;
            *discarding_oversize = false;
        } else if !bytes.is_empty() {
            lines.push(ScannedLine {
                source: source.clone(),
                end: *cursor + bytes.len() as u64,
                file_id: current_id.clone(),
                discarding_oversize: true,
                retired_generation,
                record: None,
            });
            *discarding_oversize = !final_chunk;
            *cursor += bytes.len() as u64;
            return Ok(lines);
        } else {
            return Ok(lines);
        }
    }
    for (index, byte) in bytes.iter().enumerate() {
        if index < line_start {
            continue;
        }
        if *byte != b'\n' {
            continue;
        }
        let mut line = &bytes[line_start..index];
        if line.last() == Some(&b'\r') {
            line = &line[..line.len() - 1];
        }
        let start = *cursor + line_start as u64;
        let end = *cursor + index as u64 + 1;
        if line.len() > max_line {
            warn!(source = %source, offset = start, "oversized JSONL record skipped");
            lines.push(ScannedLine {
                source: source.clone(),
                end,
                file_id: current_id.clone(),
                discarding_oversize: false,
                retired_generation,
                record: None,
            });
        } else {
            match serde_json::from_slice::<Value>(line) {
                Ok(payload) => {
                    let timestamp = payload
                        .get("timestamp_utc")
                        .and_then(Value::as_str)
                        .map(str::to_owned);
                    let id = stable_record_id(&source, current_id.as_deref(), start);
                    lines.push(ScannedLine {
                        source: source.clone(),
                        end,
                        file_id: current_id.clone(),
                        discarding_oversize: false,
                        retired_generation,
                        record: Some(Record {
                            source: source.clone(),
                            id,
                            payload,
                            timestamp,
                        }),
                    });
                }
                Err(error) => {
                    warn!(source = %source, offset = start, error = %error, "invalid JSONL record skipped");
                    lines.push(ScannedLine {
                        source: source.clone(),
                        end,
                        file_id: current_id.clone(),
                        discarding_oversize: false,
                        retired_generation,
                        record: None,
                    });
                }
            }
        }
        line_start = index + 1;
    }
    let trailing_len = bytes.len().saturating_sub(line_start);
    if trailing_len > max_line || (final_chunk && trailing_len > 0) {
        // Discard an oversized line in bounded chunks until its newline arrives.
        warn!(source = %source, offset = *cursor, "unterminated JSONL record skipped at end of file");
        let end = *cursor + bytes.len() as u64;
        lines.push(ScannedLine {
            source,
            end,
            file_id: current_id,
            discarding_oversize: !final_chunk,
            retired_generation,
            record: None,
        });
        *discarding_oversize = !final_chunk;
    }
    if let Some(last) = lines.last() {
        *cursor = last.end;
    }
    Ok(lines)
}

/// Provider boundary: the tailer and checkpoint loop depend only on this
/// batch-acceptance contract, while adapters own request mapping and auth.
#[async_trait::async_trait]
trait LogSink: Send {
    async fn deliver(&mut self, settings: &Settings, records: &[Record]) -> Result<()>;
}

struct GclSink {
    client: reqwest::Client,
    tokens: auth::TokenSource,
}

#[async_trait::async_trait]
impl LogSink for GclSink {
    async fn deliver(&mut self, settings: &Settings, records: &[Record]) -> Result<()> {
        send_batch(&self.client, &mut self.tokens, settings, records).await
    }
}

async fn send_batch(
    client: &reqwest::Client,
    tokens: &mut auth::TokenSource,
    settings: &Settings,
    records: &[Record],
) -> Result<()> {
    if records.is_empty() {
        return Ok(());
    }
    let url = format!(
        "{}/v2/entries:write",
        settings.endpoint.trim_end_matches('/')
    );
    let entries = records
        .iter()
        .map(|record| entry_for(record, settings))
        .collect::<Vec<_>>();
    let body = json!({"entries": entries});
    if serde_json::to_vec(&body)
        .map_err(|_| "could not encode GCL batch".to_owned())?
        .len()
        > settings.max_bytes
    {
        return Err("GCL batch exceeded configured byte limit".into());
    }

    let mut retry_count = 0u32;
    let mut refreshed_after_401 = false;
    loop {
        let token = tokens.get(false).await?;
        let response = client
            .post(&url)
            .bearer_auth(&token)
            .json(&body)
            .send()
            .await;
        match response {
            Ok(response) if response.status().is_success() => return Ok(()),
            Ok(response) if response.status() == reqwest::StatusCode::UNAUTHORIZED => {
                tokens.invalidate();
                if refreshed_after_401 || !tokens.can_refresh() {
                    return Err("GCL authentication rejected the configured token".into());
                }
                refreshed_after_401 = true;
                // The auth refresh budget is independent of the 5xx retry budget.
                let fresh = tokens.get(true).await?;
                let retry = client
                    .post(&url)
                    .bearer_auth(fresh)
                    .json(&body)
                    .send()
                    .await
                    .map_err(|_| "GCL retry request failed".to_owned())?;
                if retry.status().is_success() {
                    return Ok(());
                }
                if retry.status() == reqwest::StatusCode::UNAUTHORIZED {
                    tokens.invalidate();
                    return Err("GCL authentication rejected the refreshed token".into());
                }
                if retry.status().is_client_error() {
                    return Err(format!(
                        "GCL permanently rejected request ({})",
                        retry.status()
                    ));
                }
                if retry.status().is_success() {
                    return Ok(());
                }
                if retry_count >= settings.max_retries {
                    return Err(format!("GCL retry returned {}", retry.status()));
                }
                retry_count += 1;
                tokio::time::sleep(Duration::from_millis(
                    100u64.saturating_mul(1 << retry_count.min(6)),
                ))
                .await;
            }
            Ok(response) if response.status().is_client_error() => {
                return Err(format!(
                    "GCL permanently rejected request ({})",
                    response.status()
                ))
            }
            Ok(response) => {
                if retry_count >= settings.max_retries {
                    return Err(format!(
                        "GCL returned retryable status {}",
                        response.status()
                    ));
                }
                retry_count += 1;
                tokio::time::sleep(Duration::from_millis(
                    100u64.saturating_mul(1 << (retry_count - 1).min(6)),
                ))
                .await;
            }
            Err(_) => {
                if retry_count >= settings.max_retries {
                    return Err("GCL request failed after retry limit".into());
                }
                retry_count += 1;
                tokio::time::sleep(Duration::from_millis(
                    100u64.saturating_mul(1 << (retry_count - 1).min(6)),
                ))
                .await;
            }
        }
    }
}

fn entry_for(record: &Record, settings: &Settings) -> Value {
    let timestamp = record
        .timestamp
        .as_deref()
        .filter(|s| chrono_like_rfc3339(s))
        .map(str::to_owned)
        .unwrap_or_else(now_rfc3339);
    let source_name = Path::new(&record.source)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("source");
    json!({
        "logName": format!("projects/{}/logs/{}", settings.project_id, settings.log_name),
        "resource": { "type": settings.resource_type, "labels": settings.resource_labels },
        "timestamp": timestamp,
        "severity": severity(&record.payload),
        "insertId": record.id,
        "labels": { "source": source_name },
        "jsonPayload": record.payload,
    })
}

fn stable_record_id(source: &str, generation: Option<&str>, offset: u64) -> String {
    // Compact FNV-1a identity over source, file generation, and byte offset.
    // Including generation prevents a replacement file's offset zero from
    // reusing the previous generation's GCL insertId.
    let mut hash = 0xcbf29ce484222325u64;
    for byte in source
        .bytes()
        .chain(generation.unwrap_or("unknown").bytes())
        .chain(offset.to_be_bytes())
    {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    format!("{hash:016x}:{offset}")
}

fn severity(payload: &Value) -> &'static str {
    match payload
        .get("severity")
        .or_else(|| payload.get("level"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_ascii_uppercase()
        .as_str()
    {
        "DEBUG" | "TRACE" => "DEBUG",
        "INFO" | "INFORMATION" => "INFO",
        "WARN" | "WARNING" => "WARNING",
        "ERROR" => "ERROR",
        "CRITICAL" | "FATAL" => "CRITICAL",
        _ => "INFO",
    }
}

fn chrono_like_rfc3339(value: &str) -> bool {
    let bytes = value.as_bytes();
    if bytes.len() < 20
        || bytes.get(4) != Some(&b'-')
        || bytes.get(7) != Some(&b'-')
        || bytes.get(10) != Some(&b'T')
        || bytes.get(13) != Some(&b':')
        || bytes.get(16) != Some(&b':')
    {
        return false;
    }
    let number = |start: usize, end: usize| {
        std::str::from_utf8(bytes.get(start..end)?)
            .ok()?
            .parse::<u32>()
            .ok()
    };
    let (Some(year), Some(month), Some(day), Some(hour), Some(minute), Some(second)) = (
        number(0, 4),
        number(5, 7),
        number(8, 10),
        number(11, 13),
        number(14, 16),
        number(17, 19),
    ) else {
        return false;
    };
    if !(1..=12).contains(&month)
        || !(0..=23).contains(&hour)
        || !(0..=59).contains(&minute)
        || !(0..=60).contains(&second)
    {
        return false;
    }
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let days_in_month = match month {
        2 if leap => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    };
    if day == 0 || day > days_in_month {
        return false;
    }
    let mut position = 19;
    if bytes.get(position) == Some(&b'.') {
        position += 1;
        let start = position;
        while bytes.get(position).is_some_and(u8::is_ascii_digit) {
            position += 1;
        }
        if position == start {
            return false;
        }
    }
    if bytes.get(position) == Some(&b'Z') {
        return position + 1 == bytes.len();
    }
    if !matches!(bytes.get(position), Some(b'+') | Some(b'-'))
        || bytes.len() != position + 6
        || bytes.get(position + 3) != Some(&b':')
    {
        return false;
    }
    let (Some(offset_hour), Some(offset_minute)) = (
        number(position + 1, position + 3),
        number(position + 4, position + 6),
    ) else {
        return false;
    };
    offset_hour <= 23 && offset_minute <= 59
}

fn now_rfc3339() -> String {
    let elapsed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let secs = elapsed.as_secs();
    // UTC timestamp conversion without a date-time dependency.
    let days = (secs / 86_400) as i64;
    let day_secs = secs % 86_400;
    let (year, month, day) = civil_from_days(days);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}.{:03}Z",
        day_secs / 3600,
        (day_secs / 60) % 60,
        day_secs % 60,
        elapsed.subsec_millis()
    )
}

fn civil_from_days(days_since_epoch: i64) -> (i64, i64, i64) {
    let z = days_since_epoch + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let mut year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = mp + if mp < 10 { 3 } else { -9 };
    year += if month <= 2 { 1 } else { 0 };
    (year, month, day)
}

pub async fn run_from_env() -> Result<()> {
    let settings = Settings::from_env()?;
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    tokio::spawn(async move {
        if tokio::signal::ctrl_c().await.is_ok() {
            let _ = shutdown_tx.send(true);
        }
    });
    run(settings, shutdown_rx).await
}

async fn run(settings: Settings, mut shutdown: watch::Receiver<bool>) -> Result<()> {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(20))
        .build()
        .map_err(|_| "could not create HTTP client".to_owned())?;
    let tokens = auth::TokenSource::from_env(client.clone(), settings.token_skew)?;
    let mut sink = GclSink { client, tokens };
    let mut checkpoints = load_checkpoints(&settings.checkpoint).await?;
    let mut readers = BTreeMap::<String, ReaderState>::new();
    for path in &settings.sources {
        let key = source_key(path);
        let metadata = fs::metadata(path).await.ok();
        let id = metadata.as_ref().and_then(file_id);
        let saved = checkpoints.sources.get(&key).cloned().unwrap_or_default();
        let valid_saved = saved.file_id.is_none() || saved.file_id == id;
        let offset = if !valid_saved {
            0
        } else if saved.offset == 0 && !settings.backfill {
            metadata.as_ref().map(|m| m.len()).unwrap_or(0)
        } else {
            saved.offset
        };
        let file = if metadata.is_some() {
            Some(
                fs::File::open(path)
                    .await
                    .map_err(|e| format!("cannot open source {}: {e}", path.display()))?,
            )
        } else {
            None
        };
        readers.insert(
            key,
            ReaderState {
                cursor: offset,
                file_id: id,
                discarding_oversize: valid_saved && saved.discarding_oversize,
                file,
                retired: VecDeque::new(),
            },
        );
    }

    let mut pending = Vec::<ScannedLine>::new();
    let mut pending_records = Vec::<Record>::new();
    let mut pending_bytes = 0usize;
    let mut first_pending = None::<Instant>;
    let mut ticker = tokio::time::interval(settings.poll_interval);
    ticker.set_missed_tick_behavior(MissedTickBehavior::Skip);
    info!(
        sources = settings.sources.len(),
        "GCL JSONL forwarder started"
    );

    loop {
        tokio::select! {
            _ = ticker.tick() => {
                collect_new_lines(&mut sink, &settings, &mut readers, &mut pending, &mut pending_records, &mut pending_bytes, &mut first_pending, &mut checkpoints).await?;
                if first_pending.is_some_and(|started| started.elapsed() >= settings.flush_interval) {
                    flush_pending(&mut sink, &settings, &mut pending, &mut pending_records, &mut pending_bytes, &mut first_pending, &mut checkpoints).await?;
                }
            }
            changed = shutdown.changed() => {
                if changed.is_err() || *shutdown.borrow() {
                    let drain = async {
                        loop {
                            let count = collect_new_lines(&mut sink, &settings, &mut readers, &mut pending, &mut pending_records, &mut pending_bytes, &mut first_pending, &mut checkpoints).await?;
                            if count == 0 { break; }
                        }
                        flush_pending(&mut sink, &settings, &mut pending, &mut pending_records, &mut pending_bytes, &mut first_pending, &mut checkpoints).await
                    };
                    tokio::time::timeout(Duration::from_secs(30), drain).await
                        .map_err(|_| "shutdown drain timed out; unacknowledged records will replay".to_owned())??;
                    info!("GCL JSONL forwarder shutdown complete");
                    return Ok(());
                }
            }
        }
    }
}

async fn collect_new_lines(
    sink: &mut dyn LogSink,
    settings: &Settings,
    readers: &mut BTreeMap<String, ReaderState>,
    pending: &mut Vec<ScannedLine>,
    records: &mut Vec<Record>,
    pending_bytes: &mut usize,
    first_pending: &mut Option<Instant>,
    checkpoints: &mut Checkpoints,
) -> Result<usize> {
    let mut total = 0;
    for path in &settings.sources {
        let key = source_key(path);
        let max_read = settings
            .max_bytes
            .max(settings.max_line_bytes)
            .saturating_add(1);
        let found = {
            let state = readers.get_mut(&key).expect("reader initialized");
            scan_source(path, state, max_read, settings.max_line_bytes).await?
        };
        total += found.len();
        for line in found {
            if !line.retired_generation {
                readers.get_mut(&key).expect("reader initialized").cursor = line.end;
            }
            if let Some(record) = line.record.as_ref() {
                let serialized = serde_json::to_vec(&entry_for(record, settings))
                    .map_err(|_| "could not size source record".to_owned())?
                    .len();
                let extra = serialized + usize::from(!records.is_empty());
                if !records.is_empty()
                    && (records.len() >= settings.max_entries
                        || pending_bytes.saturating_add(extra) + 13 > settings.max_bytes)
                {
                    flush_pending(
                        sink,
                        settings,
                        pending,
                        records,
                        pending_bytes,
                        first_pending,
                        checkpoints,
                    )
                    .await?;
                }
                if serialized + 13 > settings.max_bytes {
                    return Err("single GCL entry exceeds configured byte limit".into());
                }
                *pending_bytes =
                    pending_bytes.saturating_add(serialized + usize::from(!records.is_empty()));
                records.push(record.clone());
            }
            if first_pending.is_none() {
                *first_pending = Some(Instant::now());
            }
            pending.push(line);
            if records.len() >= settings.max_entries || *pending_bytes >= settings.max_bytes {
                flush_pending(
                    sink,
                    settings,
                    pending,
                    records,
                    pending_bytes,
                    first_pending,
                    checkpoints,
                )
                .await?;
            }
        }
    }
    Ok(total)
}

async fn flush_pending(
    sink: &mut dyn LogSink,
    settings: &Settings,
    pending: &mut Vec<ScannedLine>,
    records: &mut Vec<Record>,
    pending_bytes: &mut usize,
    first_pending: &mut Option<Instant>,
    checkpoints: &mut Checkpoints,
) -> Result<()> {
    if pending.is_empty() {
        return Ok(());
    }
    sink.deliver(settings, records).await?;
    for line in pending.drain(..) {
        let cp = checkpoints.sources.entry(line.source.clone()).or_default();
        cp.offset = line.end;
        cp.file_id = line.file_id;
        cp.discarding_oversize = line.discarding_oversize;
    }
    save_checkpoints(&settings.checkpoint, checkpoints).await?;
    info!(
        records = records.len(),
        "GCL batch acknowledged and checkpoints saved"
    );
    records.clear();
    *pending_bytes = 0;
    *first_pending = None;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncWriteExt;

    #[test]
    fn severity_maps_common_levels() {
        assert_eq!(severity(&json!({"level":"warn"})), "WARNING");
        assert_eq!(severity(&json!({"severity":"error"})), "ERROR");
        assert_eq!(severity(&json!({"level":"verbose"})), "INFO");
    }

    #[test]
    fn timestamp_shape_detects_rfc3339() {
        assert!(chrono_like_rfc3339("2026-12-01T09:18:35.864Z"));
        assert!(chrono_like_rfc3339("2026-12-01T09:18:35+08:00"));
        assert!(!chrono_like_rfc3339("yesterday"));
        assert!(!chrono_like_rfc3339("2026-99-99T30:88:78Z"));
    }

    #[tokio::test]
    async fn scan_only_emits_complete_lines_and_skips_invalid_lines() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.jsonl");
        fs::write(&path, b"{\"ok\":1}\n{bad}\n{\"ok\":2}")
            .await
            .unwrap();
        let mut state = ReaderState::default();
        let found = scan_source(&path, &mut state, 4096, 1024).await.unwrap();
        assert_eq!(found.len(), 2);
        assert!(found[0].record.is_some());
        assert!(found[1].record.is_none());
        state.cursor = found[1].end;
        fs::write(&path, b"{\"ok\":1}\n{bad}\n{\"ok\":2}\n")
            .await
            .unwrap();
        let found = scan_source(&path, &mut state, 4096, 1024).await.unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].record.as_ref().unwrap().payload["ok"], 2);
    }

    #[tokio::test]
    async fn oversized_partial_record_is_discarded_through_newline() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("oversized.jsonl");
        fs::write(&path, format!("{{\"padding\":\"{}", "x".repeat(200)))
            .await
            .unwrap();
        let mut state = ReaderState::default();
        let first = scan_source(&path, &mut state, 4096, 100).await.unwrap();
        assert_eq!(first.len(), 1);
        assert!(first[0].record.is_none());
        state.cursor = first[0].end;
        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .await
            .unwrap()
            .write_all(b"tail\"}\n{\"ok\":true}\n")
            .await
            .unwrap();
        let rest = scan_source(&path, &mut state, 4096, 100).await.unwrap();
        assert_eq!(rest.len(), 2);
        assert!(rest[0].record.is_none());
        assert_eq!(rest[1].record.as_ref().unwrap().payload["ok"], true);
    }

    #[tokio::test]
    async fn checkpoint_round_trip_is_json_only() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("state.json");
        let mut cp = Checkpoints::default();
        cp.sources.insert(
            "source".into(),
            SourceCheckpoint {
                offset: 42,
                file_id: Some("1:2".into()),
                discarding_oversize: false,
            },
        );
        save_checkpoints(&path, &cp).await.unwrap();
        let read = load_checkpoints(&path).await.unwrap();
        assert_eq!(read.sources["source"].offset, 42);
        assert!(!fs::read_to_string(path).await.unwrap().contains("token"));
    }
}
