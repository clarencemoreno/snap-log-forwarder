# OpenSpec: Granular Task Backlog

*Instructions for LFM: Feed these tasks to Qwen one by one. Do not give Qwen more than one task at a time.*

## Phase 1: Project Scaffolding & Core Types
- [ ] **Task 1.1**: Initialize Cargo project and define dependencies.
- [ ] **Task 1.2**: Create custom error types (`src/error.rs`).
- [ ] **Task 1.3**: Define application configuration (`src/config.rs`).

## Phase 2: Core Logic Implementation
- [ ] **Task 2.1**: Implement file reading and JSON validation (`src/processor.rs` - logic only).
- [ ] **Task 2.2**: Implement processor channel loop (`src/processor.rs` - async loop).
- [ ] **Task 3.1**: Setup basic file watcher (`src/watcher.rs` - notify setup).
- [ ] **Task 3.2**: Implement debouncing and atomic-save filtering (`src/watcher.rs` - event filtering).
- [ ] **Task 4.1**: Implement HTTP client and basic POST (`src/sender.rs` - reqwest setup).
- [ ] **Task 4.2**: Implement exponential backoff retry logic (`src/sender.rs` - retry loop).

## Phase 2.5: Unit Testing & Mocking Strategy (NEW)
- [ ] **Task 2.5.1**: Define mockable traits for dependencies (`src/traits.rs`).
- [ ] **Task 2.5.2**: Write unit tests for processor logic (`src/processor.rs`).
- [ ] **Task 2.5.3**: Write unit tests for sender retry logic (`src/sender.rs`).
- [ ] **Task 2.5.4**: Write unit tests for config loading (`src/config.rs`).
- [ ] **Task 2.5.5**: Create mock API helper (`tests/mock_api.rs`).

## Phase 3: Orchestration
- [ ] **Task 5.1**: Wire up channels, spawn tasks, and graceful shutdown (`src/main.rs`).

## Phase 4: E2E Testing
- [ ] **Task 6.1**: Setup E2E test harness and Wiremock mock server (`tests/e2e.rs`).
- [ ] **Task 6.2**: Implement "Happy Path" E2E test.
- [ ] **Task 6.3**: Implement "Debouncing & Atomic Save" E2E tests.
- [ ] **Task 6.4**: Implement "Retry & Auth Failure" E2E tests.