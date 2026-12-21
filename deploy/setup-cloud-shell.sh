#!/usr/bin/env bash
# Idempotent dependency setup for the Google Cloud Shell deploy workflow.
set -euo pipefail

FORCE=0
if [ "${1:-}" = "--force" ]; then
  FORCE=1
elif [ "$#" -ne 0 ]; then
  echo "usage: deploy/setup-cloud-shell.sh [--force]" >&2
  exit 2
fi

is_cloud_shell() {
  [ "${CLOUD_SHELL:-}" = "true" ] ||
    [ -n "${DEVSHELL_PROJECT_ID:-}" ]
}

if [ "$FORCE" = 0 ] && ! is_cloud_shell; then
  echo "cloud-shell-setup: not Google Cloud Shell; dependency setup skipped"
  exit 0
fi

for command in sudo apt-get curl; do
  command -v "$command" >/dev/null 2>&1 ||
    { echo "cloud-shell-setup: required command not found: $command" >&2; exit 1; }
done

missing_packages=""
for package in shellcheck git file curl coreutils tar; do
  case "$package" in
    shellcheck) command -v shellcheck >/dev/null 2>&1 || missing_packages="$missing_packages shellcheck" ;;
    git) command -v git >/dev/null 2>&1 || missing_packages="$missing_packages git" ;;
    file) command -v file >/dev/null 2>&1 || missing_packages="$missing_packages file" ;;
    curl) command -v curl >/dev/null 2>&1 || missing_packages="$missing_packages curl" ;;
    coreutils) command -v sha256sum >/dev/null 2>&1 || missing_packages="$missing_packages coreutils" ;;
    tar) command -v tar >/dev/null 2>&1 || missing_packages="$missing_packages tar" ;;
  esac
done

if [ -n "$missing_packages" ]; then
  echo "cloud-shell-setup: installing:$missing_packages"
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $missing_packages
fi

if ! command -v cargo >/dev/null 2>&1 && [ ! -x "$HOME/.cargo/bin/cargo" ]; then
  echo "cloud-shell-setup: installing Rust/Cargo"
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs |
    sh -s -- -y --profile minimal --default-toolchain stable
fi

if [ -x "$HOME/.cargo/bin/cargo" ]; then
  export PATH="$HOME/.cargo/bin:$PATH"
fi

command -v gcloud >/dev/null 2>&1 ||
  { echo "cloud-shell-setup: gcloud CLI not found; install Google Cloud SDK or use a Google Cloud Shell session" >&2; exit 1; }
command -v cargo >/dev/null 2>&1 ||
  { echo "cloud-shell-setup: Cargo is still unavailable after setup" >&2; exit 1; }
command -v rustc >/dev/null 2>&1 ||
  { echo "cloud-shell-setup: rustc is still unavailable after setup" >&2; exit 1; }
command -v shellcheck >/dev/null 2>&1 ||
  { echo "cloud-shell-setup: shellcheck is still unavailable after setup" >&2; exit 1; }

echo "cloud-shell-setup: OK"
