## Context

This change establishes the spec-driven development workflow for the `snap-log-forwarder` Rust application. The current project has documentation scattered across multiple Markdown files without a formal architecture or testing strategy. The `openspec/` directory already exists with older task files that need to be reorganized into the proper OpenSpec structure.

## Goals / Non-Goals

**Goals:**
- Establish spec-driven workflow using OpenSpec CLI
- Create core functionality spec for file watching, JSON processing, and Cloud API integration
- Create testing spec with trait-based mocking and E2E test infrastructure
- Create mockable traits spec for unit testability
- Create E2E tests spec with Wiremock and tempfile integration
- Define technical architecture for implementation

**Non-Goals:**
- Not implementing the actual Rust code (that's in tasks.md)
- Not deciding on specific library versions (left to implementation phase)
- Not creating CI/CD pipeline (out of scope)

## Decisions

### Architecture: Async Pipeline with Channels

**Decision:** Use three async tasks (watcher, processor, sender) communicating via bounded `mpsc` channels.

**Why:**
- Decouples file watching from HTTP operations
- Bounded channels provide natural backpressure
- tokio runtime handles async I/O efficiently

**Alternatives considered:**
- Single async task with sync file reads - rejected for poor async behavior
- Unbounded channels - rejected for risk of memory exhaustion

### Mocking Strategy: Trait-Based Injection

**Decision:** Use `#[mockall::automock]` on traits for `FileSystem` and `HttpClient`.

**Why:**
- `mockall` generates mocks automatically from traits
- `#[async_trait::async_trait]` enables async methods in traits
- Clean separation between production and test implementations

**Alternatives considered:**
- Manual mock implementations - rejected for boilerplate
- Dependency injection via struct fields - rejected for ergonomic concerns

### E2E Testing: Binary Spawn + Wiremock

**Decision:** Spawn the compiled binary as a child process and use Wiremock for API simulation.

**Why:**
- Tests real execution path including CLI argument parsing
- Wiremock provides realistic HTTP server behavior
- tempfile ensures isolated file system per test

**Alternatives considered:**
- In-process testing with `#[tokio::test]` - rejected for missing binary execution path
- HTTP mocking inside app - rejected for complexity

### Retry Logic: Exponential Backoff

**Decision:** Implement exponential backoff with `2^n` second delays for 5xx errors.

**Why:**
- Standard pattern for transient failures
- Prevents overwhelming recovering service
- Configurable via `MAX_RETRIES` environment variable

**Alternatives considered:**
- Fixed delay - rejected for inflexibility
- Fibonacci backoff - rejected as non-standard

### File Watching: Parent Directory + Debounce

**Decision:** Watch parent directory (not just file) with `notify-debouncer-full`.

**Why:**
- Handles atomic saves (IDE editors rename temp files)
- Debouncer coalesces rapid events from scripts/editors
- Cross-platform support via `notify` crate

**Alternatives considered:**
- Watch file directly - rejected for missing rename events
- Manual debouncing - rejected for complexity

## Risks / Trade-offs

**Risk:** Async runtime overhead for a simple file watcher.

**Mitigation:** tokio is highly optimized; single-binary approach keeps memory footprint low (<8MB as per requirements).

**Risk:** Trait-based mocking adds complexity for new contributors.

**Mitigation:** Documentation and clear module structure; mocks are internal to tests only.

**Risk:** E2E tests may be flaky due to timing dependencies.

**Mitigation:** All tests use explicit sleeps after writes and include generous buffer times.

**Open Questions:**
- None. All technical decisions are resolved.