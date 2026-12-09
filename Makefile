.PHONY: check test test-unit unit-test test-integration test-gcl-e2e test-deploy deploy-lint build-release deploy-dry-run deploy-live run-real-gcl validate-gcl-openspec vm-status vm-start vm-wait vm-provision build-staging vm-stop

# --- titan-compiler-vm lifecycle (on-demand staging/builder VM) ---
# The VM runs only as needed: vm-start arms a cloud-side auto-stop
# (scheduling.terminationTime + STOP action) so a forgotten session cannot
# burn money; vm-stop is always available and verifies TERMINATED. Operator
# host is macOS (BSD date).
GCP_PROJECT ?= portfolio-manager-485109
GCP_ZONE ?= us-central1-a
COMPILER_VM ?= titan-compiler-vm
VM_AUTO_STOP_MINUTES ?= 25

vm-status: ## Show titan-compiler-vm state, machine type, auto-stop time
	@gcloud compute instances describe $(COMPILER_VM) \
		--project=$(GCP_PROJECT) --zone=$(GCP_ZONE) \
		--format='table(name,status.basename(),machineType.basename(),scheduling.terminationTime,scheduling.preemptible)'

vm-start: ## Start the VM, wait for RUNNING, arm the cloud auto-stop
	# termination_time can only be set while the instance is STOPPED (GCP
	# rejects changes while RUNNING), so arm the auto-stop FIRST, then start.
	@stop_at=$$(date -u -v+$(VM_AUTO_STOP_MINUTES)M +%Y-%m-%dT%H:%M:%SZ); \
	gcloud beta compute instances set-scheduling $(COMPILER_VM) \
		--project=$(GCP_PROJECT) --zone=$(GCP_ZONE) \
		--termination-time="$$stop_at" --instance-termination-action=STOP \
		|| { echo "vm-start: could not arm auto-stop (instance already RUNNING? stop it first)" >&2; exit 1; }
	@gcloud compute instances start $(COMPILER_VM) --project=$(GCP_PROJECT) --zone=$(GCP_ZONE)
	@st=""; for i in $$(seq 1 60); do \
		st=$$(gcloud compute instances describe $(COMPILER_VM) --project=$(GCP_PROJECT) --zone=$(GCP_ZONE) --format='value(status)'); \
		[ "$$st" = RUNNING ] && break; sleep 2; \
	done; \
	[ "$$st" = RUNNING ] || { echo "vm-start: not RUNNING after 120s" >&2; exit 1; }
	@gcloud compute instances describe $(COMPILER_VM) --project=$(GCP_PROJECT) --zone=$(GCP_ZONE) \
		--format='value(scheduling.terminationTime)' | grep -q . \
		|| { echo "vm-start: auto-stop time not set/readable" >&2; exit 1; }
	@echo "vm-start: RUNNING; cloud auto-stop armed (see vm-status)"

vm-wait: ## Block until IAP SSH into the VM answers (bounded 180s)
	@for i in $$(seq 1 60); do \
		if gcloud compute ssh $(COMPILER_VM) --project=$(GCP_PROJECT) --zone=$(GCP_ZONE) \
			--tunnel-through-iap --command='true' >/dev/null 2>&1; then \
			echo "vm-wait: IAP SSH reachable"; exit 0; \
		fi; \
		sleep 3; \
	done; \
	echo "vm-wait: IAP SSH not reachable after 180s" >&2; exit 1

# Every target that powers the VM on MUST stop it again before returning —
# success or failure — never relying on the cloud auto-stop as the primary
# mechanism (it is only the safety net). The rc-preserving guard below runs
# vm-stop even when the body fails.
vm-provision: vm-wait ## Idempotent staging prerequisites on the VM, then stop the VM
	@rc=0; { \
		gcloud compute scp --project=$(GCP_PROJECT) --zone=$(GCP_ZONE) --tunnel-through-iap \
			deploy/provision.sh $(COMPILER_VM):provision.sh >/dev/null && \
		gcloud compute ssh $(COMPILER_VM) --project=$(GCP_PROJECT) --zone=$(GCP_ZONE) \
			--tunnel-through-iap --command 'bash ~/provision.sh'; \
	} || rc=$$?; \
	$(MAKE) vm-stop || { echo "vm-provision: WARNING vm-stop FAILED — stop the VM manually" >&2; rc=1; }; \
	exit $$rc

# Already-merged application SHA to build (default: origin/main). The VM
# never builds from a branch name or local HEAD.
SRC_SHA ?= $(shell git rev-parse origin/main)

build-staging: vm-start vm-wait ## Build SRC_SHA on the VM (tests + 15-min deadline), verify ELF, emit manifest, then stop the VM
	@rc=0; { \
		echo "build-staging: building merged SHA $(SRC_SHA)" && \
		git archive --format=tar.gz -o /tmp/snap-src.tar.gz $(SRC_SHA) && \
		gcloud compute scp --project=$(GCP_PROJECT) --zone=$(GCP_ZONE) --tunnel-through-iap \
			/tmp/snap-src.tar.gz deploy/build-staging.sh $(COMPILER_VM):/tmp/ >/dev/null && \
		gcloud compute ssh $(COMPILER_VM) --project=$(GCP_PROJECT) --zone=$(GCP_ZONE) \
			--tunnel-through-iap --command "GIT_SHA='$(SRC_SHA)' bash /tmp/build-staging.sh /tmp/snap-src.tar.gz"; \
	} || rc=$$?; \
	if [ "$$rc" = 0 ]; then \
		gcloud compute scp --project=$(GCP_PROJECT) --zone=$(GCP_ZONE) --tunnel-through-iap \
			$(COMPILER_VM):/var/lib/snap-staging/build/build-manifest.env /tmp/snap-build-manifest.env >/dev/null 2>&1 \
			&& echo "build-staging: manifest saved to /tmp/snap-build-manifest.env" || rc=1; \
	fi; \
	rm -f /tmp/snap-src.tar.gz; \
	$(MAKE) vm-stop || { echo "build-staging: WARNING vm-stop FAILED — stop the VM manually" >&2; rc=1; }; \
	exit $$rc

vm-stop: ## Stop the VM and verify TERMINATED
	@gcloud compute instances stop $(COMPILER_VM) --project=$(GCP_PROJECT) --zone=$(GCP_ZONE)
	@for i in $$(seq 1 60); do \
		st=$$(gcloud compute instances describe $(COMPILER_VM) --project=$(GCP_PROJECT) --zone=$(GCP_ZONE) --format='value(status)'); \
		[ "$$st" = TERMINATED ] && { echo "vm-stop: TERMINATED"; exit 0; }; sleep 2; \
	done; echo "vm-stop: not TERMINATED after 120s" >&2; exit 1

check:
	cargo check

test:
	cargo test -- --test-threads=1

# Deploy script harness (stubbed ssh/scp/systemctl; no VM access required).
test-deploy:
	bash deploy/tests/run_tests.sh

# Lint the deploy scripts (syntax + shellcheck when available).
# `bash -n` parses only its first file argument, so lint each script separately.
deploy-lint:
	@for f in deploy/deploy.sh deploy/install.sh deploy/tests/run_tests.sh; do \
		bash -n "$$f" || exit 1; \
		shellcheck -S warning -x "$$f" || exit 1; \
	done
	@echo "deploy-lint: OK"

build-release:
	cargo build --release --bin snap-log-forwarder

# Staged, manual deploy workflow. Each target is independently invokable;
# nothing here reaches the runtime VM except the explicit deploy wrappers.
deploy-dry-run:
	@test -n "$(SHA)" || { echo "usage: make deploy-dry-run SHA=<merged-sha> TRADER_HOST=<user@internal-ip>" >&2; exit 2; }
	@test -n "$(TRADER_HOST)" || { echo "TRADER_HOST is required" >&2; exit 2; }
	SHA="$(SHA)" TRADER_HOST="$(TRADER_HOST)" deploy/deploy.sh "$(SHA)" --dry-run

deploy-live:
	@test -n "$(SHA)" || { echo "usage: make deploy-live SHA=<merged-sha> TRADER_HOST=<user@internal-ip>" >&2; exit 2; }
	@test -n "$(TRADER_HOST)" || { echo "TRADER_HOST is required" >&2; exit 2; }
	SHA="$(SHA)" TRADER_HOST="$(TRADER_HOST)" deploy/deploy.sh "$(SHA)"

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
