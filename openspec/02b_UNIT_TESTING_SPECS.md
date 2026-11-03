# OpenSpec: Unit Testing & Mocking Strategy

## 1. Testing Philosophy

This project uses a **hybrid testing approach**:

1. **Unit Tests** (`#[cfg(test)]` in each module): Fast, isolated, test internal logic with **mocked dependencies** via trait injection.
2. **Integration/E2E Tests** (`tests/` directory): Full-stack tests that spawn the binary and verify end-to-end behavior.

## 2. Mocking Strategy

### 2.1 Dependency Injection via Traits

Instead of hard-coding `reqwest::Client` or `tokio::fs`, we define **mockable traits**:

```rust
// src/traits.rs
use std::path::PathBuf;
use serde_json::Value;

#[mockall::automock]
pub trait FileSystem {
    async fn read_to_bytes(&self, path: &PathBuf) -> Result<Vec<u8>, std::io::Error>;
}

#[mockall::automock]
pub trait HttpClient {
    async fn post_json(&self, url: &str, api_key: &str, payload: &Value) -> Result<(), AppError>;
}
```

### 2.2 Production Implementations

Production code uses concrete structs that wrap the real implementations:

```rust
// src/fs.rs (for production)
pub struct RealFileSystem;

#[async_trait::async_trait]
impl FileSystem for RealFileSystem {
    async fn read_to_bytes(&self, path: &PathBuf) -> Result<Vec<u8>, std::io::Error> {
        tokio::fs::read(path).await
    }
}
```

### 2.3 Mock Usage in Unit Tests

```rust
// src/processor.rs (test module)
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
        
        let result = read_and_validate_with_fs(PathBuf::from("/fake/path"), &mock_fs).await;
        assert!(result.is_some());
    }
}
```

## 3. Updated Dependencies for Testing

### `Cargo.toml` Additions

```toml
[dependencies]
# ... existing dependencies ...

# Async support for traits
async-trait = "0.1"

[dev-dependencies]
# Unit testing mocks
mockall = "0.11"
# E2E testing (existing)
wiremock = "0.5"
tempfile = "3"
```

## 4. Task Details

### Task 2.5.1: Define mockable traits
**Target**: `src/traits.rs`
**Steps**:
1. Create `src/traits.rs`.
2. Define `FileSystem` trait with `read_to_bytes` method (async).
3. Define `HttpClient` trait with `post_json` method (async).
4. Add `#[mockall::automock]` attribute to each trait.
5. Ensure `src/lib.rs` or `main.rs` declares `mod traits;`.

**Acceptance**: `cargo test --lib` runs without errors.

### Task 2.5.2: Write unit tests for processor logic
**Target**: `src/processor.rs`
**Steps**:
1. In `src/processor.rs`, add a `#[cfg(test)] mod tests { ... }` block.
2. Import `MockFileSystem` from `super::traits`.
3. Write `test_read_and_validate_success`: Verifies valid JSON is parsed and returned.
4. Write `test_read_and_validate_invalid_json`: Verifies invalid JSON returns `None` and logs a warning.
5. Write `test_read_and_validate_file_not_found`: Verifies file not found returns `Ok(None)`.

**Acceptance**: All 3 tests pass with `cargo test --lib processor`.

### Task 2.5.3: Write unit tests for sender retry logic
**Target**: `src/sender.rs`
**Steps**:
1. In `src/sender.rs`, add a `#[cfg(test)] mod tests { ... }` block.
2. Import `MockHttpClient`.
3. Write `test_send_payload_success`: Verifies successful POST.
4. Write `test_send_payload_4xx_fail_fast`: Verifies 4xx errors don't retry.
5. Write `test_send_payload_5xx_retry`: Verifies 5xx errors trigger retry with exponential backoff.

**Acceptance**: All 3 tests pass with `cargo test --lib sender`.

### Task 2.5.4: Write unit tests for config loading
**Target**: `src/config.rs`
**Steps**:
1. In `src/config.rs`, add a `#[cfg(test)] mod tests { ... }` block.
2. Write `test_load_config_from_env`: Sets env vars and verifies config loads correctly.
3. Write `test_load_config_with_defaults`: Verifies defaults (debounce_ms=500, max_retries=3).

**Acceptance**: All 2 tests pass with `cargo test --lib config`.

### Task 2.5.5: Create mock API helper
**Target**: `tests/mock_api.rs`
**Steps**:
1. Create `tests/mock_api.rs`.
2. Define `setup_mock_server()` function that returns a `MockServer` with common configurations.
3. Define `expect_json_post(url, api_key, payload)` helper for E2E tests.
4. Define `expect_json_post_with_status(url, api_key, payload, status)` for error scenarios.

**Acceptance**: Test harness can import and use helpers for all E2E tests.

## 5. Implementation Order

**Do these tasks in sequence**. Each task builds on the previous one:

1. **Task 2.5.1** (traits) → Foundation for all unit testing.
2. **Task 2.5.2-2.5.4** (unit tests) → Verify individual modules work in isolation.
3. **Task 2.5.5** (mock helper) → Prepares for E2E tests.

## 6. Expected Outcomes

After Phase 2.5:
- Every module has unit tests with mocked dependencies.
- Mock helpers reduce boilerplate in E2E tests.
- Coverage is high for core logic before full E2E testing begins.