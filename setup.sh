#!/usr/bin/env bash
# setup.sh — Master bootstrap CLI for the homelab server.
# Usage:
#   sudo ./setup.sh --all
#   sudo ./setup.sh --step 00
#   sudo ./setup.sh --step 00,01,02
#   ./setup.sh --all --dry-run
#   ./setup.sh                 (interactive)
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "${ROOT}/lib/common.sh"
load_env_file

usage() {
  cat <<'EOF'
Usage: setup.sh [--all | --step NN[,NN...]] [--dry-run]

Steps:
  00  preflight (read-only checks)
  01  base hardening (dirs, journald, swap 2G, sysctl, unattended-upgrades)
  02  SSH hardening + UFW + Tailscale (lockout guarded)
  03  Docker Engine + daemon.json (log rotation, live-restore)
  04  Caddy host (public :8080 / private :8081)
  05  Tailscale routes (Funnel :443, Serve :8443)
  06  systemd timers (cleanup + backup)
  07  Python 3 admin wrapper (127.0.0.1:4002, sudoers, systemd)
  08  shared PostgreSQL 16 database (internal Docker network, no published ports)
  09  post-setup verification tests + E2E smoke-test (one-shot)

Flags:
  --all        run all steps in order
  --step LIST  run specific step numbers (comma-separated)
  --dry-run    print planned actions without changing the host
EOF
}

ALL=false
STEPS=""
DRY_RUN="${DRY_RUN:-false}"
while [ $# -gt 0 ]; do
  case "$1" in
    --all) ALL=true ;;
    --dry-run) DRY_RUN=true ;;
    --step)
      shift
      STEPS="${1:-}"
      [ -n "$STEPS" ] || die "--step requires a value (e.g. --step 00 or --step 00,01)"
      shift
      continue
      ;;
    --step=*) STEPS="${1#--step=}" ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
  shift
done
export DRY_RUN

list_modules() {
  find "${ROOT}/setup" -maxdepth 1 -type f -name '[0-9][0-9]-*.sh' | sort
}

run_step() {
  local nn="$1" mod
  mod="$(find "${ROOT}/setup" -maxdepth 1 -type f -name "${nn}-*.sh" | sort | head -n 1)"
  [ -n "$mod" ] || die "no setup module found for step ${nn}"
  log_step "step ${nn}: $(basename "$mod")"
  if [ "$DRY_RUN" = "true" ]; then
    HOMELAB_ROOT="${ROOT}" DRY_RUN=true bash "$mod" --dry-run
  else
    HOMELAB_ROOT="${ROOT}" DRY_RUN=false bash "$mod"
  fi
}

if [ "$DRY_RUN" != "true" ]; then
  require_root
fi

if [ "$ALL" = "false" ] && [ -z "$STEPS" ]; then
  if [ -t 0 ]; then
    printf 'Available steps:\n'
    for m in $(list_modules); do
      printf '  %s\n' "$(basename "$m")"
    done
    read -r -p "Run which steps? (e.g. 00,01,02 or 'all'): " answer
    case "$answer" in
      all|ALL) ALL=true ;;
      *) STEPS="$answer" ;;
    esac
  else
    usage
    exit 2
  fi
fi

if [ "$ALL" = "true" ]; then
  for m in $(list_modules); do
    nn="$(basename "$m" | cut -c1-2)"
    run_step "$nn"
  done
  log_info "all setup steps completed"
  exit 0
fi

# Normalize comma/space separated step list.
STEPS="$(printf '%s' "$STEPS" | tr ',' ' ')"
for nn in $STEPS; do
  case "$nn" in
    [0-9][0-9]) ;;
    *) die "invalid step number: ${nn} (expected 2 digits, e.g. 00)" ;;
  esac
  run_step "$nn"
done
log_info "setup steps completed: ${STEPS}"
