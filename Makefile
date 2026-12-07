.PHONY: check test test-unit unit-test test-integration test-gcl-e2e test-deploy run-real-gcl validate-gcl-openspec

check:
	cargo check

test:
	cargo test -- --test-threads=1

# Deploy script harness (stubbed ssh/scp/systemctl; no VM access required).
test-deploy:
	bash deploy/tests/run_tests.sh

# Unit tests only (library and binary test modules).
test-unit:
	cargo test --lib --bins -- --test-threads=1

# Alias for the conventional unit-test spelling.
unit-test: test-unit

# All integration test binaries, including the legacy and GCL E2E suites.
test-integration:
	cargo test --test e2e --test gcl_e2e -- --test-threads=1

# Runs the GCL end-to-end simulation with local Wiremock services only.
test-gcl-e2e:
	cargo test --test gcl_e2e -- --test-threads=1

# Runs the real GCL forwarder against Titan-Trader diagnostics. Defaults to
# tail mode so an initial run does not replay the existing log history.
run-real-gcl:
	@test -n "$(GCL_PROJECT_ID)" || (echo "Set GCL_PROJECT_ID (for example: make run-real-gcl GCL_PROJECT_ID=my-gcp-project)" >&2; exit 2)
	@test -f "$(or $(EVENTS_LOG),$(HOME)/.local/share/titan-trader/daily-runtime/diagnostics/events.jsonl)" || (echo "events.jsonl not found; override EVENTS_LOG=/path/to/events.jsonl" >&2; exit 2)
	@test -f "$(or $(APPLICATION_LOG),$(HOME)/.local/share/titan-trader/daily-runtime/diagnostics/application.jsonl)" || (echo "application.jsonl not found; override APPLICATION_LOG=/path/to/application.jsonl" >&2; exit 2)
	cargo build --release --bin snap-log-forwarder
	SINK_PROVIDER=gcp \
	SOURCE_PATHS="$(or $(EVENTS_LOG),$(HOME)/.local/share/titan-trader/daily-runtime/diagnostics/events.jsonl),$(or $(APPLICATION_LOG),$(HOME)/.local/share/titan-trader/daily-runtime/diagnostics/application.jsonl)" \
	STARTUP_POLICY="$(or $(STARTUP_POLICY),tail)" \
	CHECKPOINT_PATH="$(or $(CHECKPOINT_PATH),$(HOME)/.local/share/titan-trader/daily-runtime/diagnostics/snap-log-checkpoints.json)" \
	GCL_PROJECT_ID="$(GCL_PROJECT_ID)" \
	GCL_LOG_NAME="$(or $(GCL_LOG_NAME),titan-trader-diagnostics)" \
	exec ./target/release/snap-log-forwarder

validate-gcl-openspec:
	openspec validate gcl-e2e-log-push-simulation --type change --strict --no-interactive
