.PHONY: help check test test-unit unit-test test-integration test-gcl-e2e test-deploy test-deploy-integration test-cloud-shell-deploy deploy-lint cloud-shell-setup build-release deploy-dry-run deploy-live deploy-cloud-shell deploy-cloud-shell-staging-main deploy-cloud-shell-production-main deploy-staging deploy-production deploy-staging-dry-run deploy-staging-preflight drill-health-failure-staging drill release-staging-lease release-lease run-real-gcl validate-gcl-openspec cold-start phase2-acquire phase2-start phase2-baseline phase2-provision phase2-verify phase2-preflight phase2-dryrun phase2-stop phase2-all bootstrap mvp-mac-host-preflight mvp-mac-staging-preflight mvp-mac-staging-dry-run mvp-mac-staging-live mvp-mac-staging-drill mvp-mac-staging mvp-deploy mvp-cleanup-status mvp-cloud-shell-host-preflight mvp-cloud-shell-staging-preflight mvp-cloud-shell-staging-dry-run test-reservation-helper-resolution test-mvp-cloud-shell test-mvp-mac test-production-migration migrate-production-contract migrate-production-contract-dry-run migrate-production-contract-apply

# One-line operator commands (Cloud Shell). Defaults live here / in the
# scripts: project, zone, instances, evidence bucket, reservation-helper
# auto-detection, SSH key/user derivation. No exports needed for the
# common paths; override only when deliberately changing a default.
help:
	@echo "make deploy-staging            # deploy origin/main to staging (live)"
	@echo "make deploy-staging-dry-run    # staging dry-run of origin/main"
	@echo "make deploy-staging-preflight  # staging preflight of origin/main"
	@echo "make deploy-production         # deploy origin/main to production (confirm DEPLOY)"
	@echo "make drill                     # 2.8 forced health-failure drill (staging)"
	@echo "make release-lease             # release retained staging reservation"
	@echo "make phase2-all                # Phase 2 evidence re-run sequence"
	@echo "make cold-start                # 2.9: reserve/start/lock/preflight/stop/release"
	@echo "make deploy-lint               # lint deploy scripts"
	@echo "make mvp-mac-host-preflight    # verify local Mac tools and IAP SSH prerequisites"
	@echo "make mvp-mac-staging-preflight SHA=<40-hex> # read-only staging contract check"
	@echo "make mvp-mac-staging-dry-run SHA=<40-hex>   # read-only staging dry-run"
	@echo "make mvp-mac-staging-live SHA=<40-hex>     # live staging MVP deploy"
	@echo "make mvp-mac-staging-drill SHA=<40-hex>    # staged forced-health-failure drill"
	@echo "make mvp-mac-staging SHA=<40-hex>          # preflight + dry-run + live staging"
	@echo "make mvp-deploy PLATFORM=mac ENVIRONMENT=<staging|production> SHA=<40-hex>"
	@echo "make mvp-cleanup-status ENVIRONMENT=<staging|production>"
	@echo "make mvp-cloud-shell-host-preflight"
	@echo "make mvp-cloud-shell-staging-preflight SHA=<40-hex>"
	@echo "make mvp-cloud-shell-staging-dry-run SHA=<40-hex>"
	@echo "make mvp-cloud-shell-production-preflight"
	@echo "make mvp-cloud-shell-production-dry-run SHA=<40-hex>"
	@echo "make mvp-cloud-shell-production-live SHA=<40-hex>"
	@echo "make mvp-deploy PLATFORM=cloud-shell ENVIRONMENT=<staging|production> SHA=<40-hex>"

SNAP_DEPLOY_EVIDENCE_BUCKET ?= titan-project-10122026-snap-deploy-evidence
export SNAP_DEPLOY_EVIDENCE_BUCKET

GCP_PROJECT ?= portfolio-manager-485109
GCP_ZONE ?= us-central1-a
STAGING_INSTANCE ?= titan-compiler-vm
PRODUCTION_INSTANCE ?= portfolio-manager-rust
export GCP_PROJECT GCP_ZONE STAGING_INSTANCE PRODUCTION_INSTANCE

check:
	cargo check

test:
	cargo test -- --test-threads=1

# Deploy script harness (stubbed ssh/scp/systemctl; no VM access required).
test-deploy: deploy-lint
	bash deploy/tests/run_tests.sh

# Opt-in real-Linux integration suite for the deploy path (destructive;
# dedicated Debian test VM only (re-used across runs) — see docs/deploy-runbook.md §Integration suite).
# Exits immediately unless RUN_INTEGRATION=1 is set on the target VM.
test-deploy-integration:
	bash deploy/tests/integration.sh

# Cloud Shell wrapper harness (stubbed gcloud/cargo; no VM mutation).
test-cloud-shell-deploy: deploy-lint
	bash deploy/tests/test_cloud_shell_deploy.sh

test-reservation-helper-resolution: deploy-lint
	bash deploy/tests/test_resolve_titan_infra_helper.sh

test-mvp-cloud-shell: deploy-lint
	bash deploy/tests/test_mvp_cloud_shell.sh

test-mvp-mac: deploy-lint
	bash deploy/tests/test_mvp_mac.sh

migrate-production-contract:
	@deploy/migrate-production-contract.sh --preflight-only

migrate-production-contract-dry-run:
	@deploy/migrate-production-contract.sh --dry-run

migrate-production-contract-apply:
	@deploy/migrate-production-contract.sh --apply

test-production-migration: deploy-lint
	bash deploy/tests/test_migrate_production_contract.sh

# 2.8 drill harness (stubbed gcloud/ssh/reservation helper; no VM access).
test-drill:
	bash deploy/tests/test_drill_health_failure.sh

# Install shellcheck only if missing (no-op once installed). Portable:
# brew on macOS, apt-get on Linux. `deploy-lint` depends on this so a
# bare `make deploy-lint` works on a fresh Cloud Shell; `make
# deploy-cloud-shell` already covers it via cloud-shell-setup.
bootstrap:
	@if command -v shellcheck >/dev/null 2>&1; then \
		echo "shellcheck is already installed."; \
	else \
		case "$$(uname -s)" in \
			Darwin) \
				command -v brew >/dev/null 2>&1 || { echo "Error: Homebrew is required on macOS."; exit 1; }; \
				brew install shellcheck ;; \
			Linux) \
				if command -v apt-get >/dev/null 2>&1; then \
					sudo apt-get update && sudo apt-get install -y shellcheck; \
				else \
					echo "Error: Unsupported Linux package manager. Install shellcheck manually."; \
					exit 1; \
				fi ;; \
			*) \
				echo "Error: Unsupported OS. Install shellcheck manually."; \
				exit 1 ;; \
		esac; \
	fi

# Lint the deploy scripts (syntax + shellcheck, mandatory).
# `bash -n` parses only its first file argument, so lint each script separately.
deploy-lint: bootstrap
	@for f in deploy/*.sh deploy/tests/*.sh; do \
		bash -n "$$f" || { echo "deploy-lint: FAIL bash -n $$f (syntax error; see output above) — fix the syntax, then re-run make deploy-lint" >&2; exit 1; }; \
		shellcheck --shell=bash --severity=warning --external-sources "$$f" || { echo "deploy-lint: FAIL shellcheck $$f (see findings above) — fix the warning, then re-run make deploy-lint" >&2; exit 1; }; \
	done
	@echo "deploy-lint: OK"

# Install or update local dependencies needed to run deployment tooling in
# Google Cloud Shell. Missing Rust/Cargo and shellcheck are installed
# automatically; gcloud is expected to be provided by Cloud Shell.
cloud-shell-setup:
	deploy/setup-cloud-shell.sh --force

mvp-mac-host-preflight:
	@deploy/mvp-mac.sh host-preflight

mvp-mac-staging-preflight:
	@test -n "$(SHA)" || { echo "usage: make mvp-mac-staging-preflight SHA=<40-hex>" >&2; exit 2; }
	@deploy/mvp-mac.sh staging-preflight "$(SHA)"

mvp-mac-staging-dry-run:
	@test -n "$(SHA)" || { echo "usage: make mvp-mac-staging-dry-run SHA=<40-hex>" >&2; exit 2; }
	@deploy/mvp-mac.sh staging-dry-run "$(SHA)"

mvp-mac-staging-live:
	@test -n "$(SHA)" || { echo "usage: make mvp-mac-staging-live SHA=<40-hex>" >&2; exit 2; }
	@deploy/mvp-mac.sh staging-live "$(SHA)"

mvp-mac-staging-drill:
	@test -n "$(SHA)" || { echo "usage: make mvp-mac-staging-drill SHA=<40-hex>" >&2; exit 2; }
	@deploy/mvp-mac.sh staging-drill "$(SHA)"

mvp-mac-staging:
	@test -n "$(SHA)" || { echo "usage: make mvp-mac-staging SHA=<40-hex>" >&2; exit 2; }
	@deploy/mvp-mac.sh staging "$(SHA)"

mvp-deploy:
	@test "$(PLATFORM)" = "mac" -o "$(PLATFORM)" = "cloud-shell" || { echo "usage: PLATFORM=mac|cloud-shell ENVIRONMENT=<staging|production> SHA=<40-hex>" >&2; exit 2; }
	@test -n "$(ENVIRONMENT)" || { echo "ENVIRONMENT is required" >&2; exit 2; }
	@test -n "$(SHA)" || { echo "SHA=<40-hex> is required" >&2; exit 2; }
	@case "$(PLATFORM)" in \
		mac) LIVE="$(LIVE)" deploy/mvp-mac.sh deploy "$(ENVIRONMENT)" "$(SHA)" ;; \
		cloud-shell) LIVE="$(LIVE)" deploy/mvp-cloud-shell.sh deploy "$(ENVIRONMENT)" "$(SHA)" ;; \
	esac

mvp-cleanup-status:
	@test -n "$(ENVIRONMENT)" || { echo "ENVIRONMENT is required" >&2; exit 2; }
	@deploy/mvp-mac.sh cleanup-status "$(ENVIRONMENT)"

mvp-cloud-shell-host-preflight:
	@deploy/mvp-cloud-shell.sh host-preflight

mvp-cloud-shell-staging-preflight:
	@test -n "$(SHA)" || { echo "usage: make mvp-cloud-shell-staging-preflight SHA=<40-hex>" >&2; exit 2; }
	@deploy/mvp-cloud-shell.sh staging-preflight "$(SHA)"

mvp-cloud-shell-staging-dry-run:
	@test -n "$(SHA)" || { echo "usage: make mvp-cloud-shell-staging-dry-run SHA=<40-hex>" >&2; exit 2; }
	@deploy/mvp-cloud-shell.sh staging-dry-run "$(SHA)"

mvp-cloud-shell-production-preflight:
	@deploy/mvp-cloud-shell.sh production-preflight

mvp-cloud-shell-production-dry-run:
	@test -n "$(SHA)" || { echo "usage: make mvp-cloud-shell-production-dry-run SHA=<40-hex>" >&2; exit 2; }
	@deploy/mvp-cloud-shell.sh production-dry-run "$(SHA)"

mvp-cloud-shell-production-live:
	@test -n "$(SHA)" || { echo "usage: make mvp-cloud-shell-production-live SHA=<40-hex>" >&2; exit 2; }
	@deploy/mvp-cloud-shell.sh production-live "$(SHA)"

build-release:
	cargo build --release --bin snap-log-forwarder

# Staged, manual deploy workflow. Each target is independently invokable;
# nothing here reaches the runtime VM except the explicit deploy wrappers.
deploy-dry-run: deploy-lint
	@test -n "$(SHA)" || { echo "usage: make deploy-dry-run SHA=<merged-sha> TRADER_HOST=<user@internal-ip>" >&2; exit 2; }
	@test -n "$(TRADER_HOST)" || { echo "TRADER_HOST is required" >&2; exit 2; }
	SHA="$(SHA)" TRADER_HOST="$(TRADER_HOST)" deploy/deploy.sh "$(SHA)" --dry-run

deploy-live: deploy-lint
	@test -n "$(SHA)" || { echo "usage: make deploy-live SHA=<merged-sha> TRADER_HOST=<user@internal-ip>" >&2; exit 2; }
	@test -n "$(TRADER_HOST)" || { echo "TRADER_HOST is required" >&2; exit 2; }
	SHA="$(SHA)" TRADER_HOST="$(TRADER_HOST)" deploy/deploy.sh "$(SHA)"

# Operator-run Google Cloud Shell deployment. A live production deploy requires
# CONFIRM_PRODUCTION=1, an interactive "DEPLOY" response, and an evidence bucket.
deploy-cloud-shell: deploy-lint
	@test -n "$(SHA)" || { echo "usage: make deploy-cloud-shell SHA=<merged-sha> ENVIRONMENT=<staging|production>" >&2; exit 2; }
	@test -n "$(ENVIRONMENT)" || { echo "ENVIRONMENT is required" >&2; exit 2; }
	@deploy/setup-cloud-shell.sh
	deploy/cloud-shell-deploy.sh \
		--sha "$(SHA)" \
		--environment "$(ENVIRONMENT)" \
		$(if $(filter 1,$(CONFIRM_PRODUCTION)),--confirm-production) \
		$(if $(filter 1,$(DRY_RUN_ONLY)),--dry-run-only) \
		$(if $(filter 1,$(PREFLIGHT_ONLY)),--preflight-only)

# Deploy origin/main to the staging VM without requiring SHA or ENVIRONMENT
# arguments. Fetches first so origin/main is current. Requires
# SNAP_DEPLOY_EVIDENCE_BUCKET for the live deploy (default exported above).
deploy-cloud-shell-staging-main:
	@git fetch origin main && SHA="$$(git rev-parse origin/main)" && \
		deploy/setup-cloud-shell.sh && \
		deploy/cloud-shell-deploy.sh --sha "$$SHA" --environment staging

deploy-staging: deploy-cloud-shell-staging-main

deploy-staging-dry-run:
	@git fetch origin main && SHA="$$(git rev-parse origin/main)" && \
		deploy/setup-cloud-shell.sh && \
		deploy/cloud-shell-deploy.sh --sha "$$SHA" --environment staging --dry-run-only

deploy-staging-preflight:
	@git fetch origin main && SHA="$$(git rev-parse origin/main)" && \
		deploy/setup-cloud-shell.sh && \
		deploy/cloud-shell-deploy.sh --sha "$$SHA" --environment staging --preflight-only

# 2.8 forced health-failure drill (staging only, one-off acceptance).
# Orchestrates acquire -> direct deploy.sh with HEALTH_CHECK_CMD='false'
# -> stop/release -> restore via deploy-cloud-shell-staging-main.
# Requires no SNAP_SSH exports: key defaults to
# $HOME/.ssh/google_compute_engine (falling back to
# $HOME/.ssh/id_ed25519) and user is derived from the active
# gcloud account (explicit exports still win). Confirm DEPLOY promptly
# in step 6.
drill-health-failure-staging:
	@deploy/drill-health-failure.sh || { rc=$$?; echo "make drill: FAILED (exit $$rc) — cause is in the drill output above / evidence/phase2-rerun/*/drill.log; fix the cause, then re-run 'make drill'" >&2; exit $$rc; }

drill: drill-health-failure-staging

# Release a retained staging reservation lease, fail-closed: verify
# exact identity, confirm VM TERMINATED, clear scheduling, verify
# clear, release exact run-id/generation, confirm absent. No
# force-release. Identity from RESERVATION_RUN_ID/RESERVATION_GENERATION
# or RESERVATION_IDENTITY_FILE (default evidence/phase2-rerun/.reservation-identity).
release-staging-lease:
	@deploy/release-staging-lease.sh

release-lease: release-staging-lease

# Deploy origin/main to the production VM. The wrapper still requires an
# evidence bucket and the interactive DEPLOY confirmation.
deploy-cloud-shell-production-main:
	@git fetch origin main && SHA="$$(git rev-parse origin/main)" && \
		deploy/setup-cloud-shell.sh && \
		deploy/cloud-shell-deploy.sh --sha "$$SHA" --environment production --confirm-production

deploy-production: deploy-cloud-shell-production-main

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

# Phase 2 evidence re-runs (Cloud Shell only). One-line targets; defaults
# for project/zone/instance/GCL_PROJECT_ID/PHASE2_SHA live in
# deploy/phase2-rerun.sh. COMPILER_VM_RESERVATION_HELPER is auto-detected
# from common Titan-Infra checkout locations (explicit export wins);
# SNAP_SSH_USER defaults to the OS Login username derived from the
# fixed constant clydemoreno_gmail_com (export to override).
# Run in order, or `make phase2-all` for the whole sequence.
cold-start:
	@bash deploy/phase2-rerun.sh cold-start

phase2-acquire phase2-start phase2-baseline phase2-provision phase2-verify phase2-preflight phase2-dryrun phase2-stop phase2-all:
	@bash deploy/phase2-rerun.sh $(subst phase2-,,$@)

validate-gcl-openspec:
	openspec validate gcl-e2e-log-push-simulation --type change --strict --no-interactive
