#!/usr/bin/env bash
# scripts/cleanup-disk.sh — Safe disk cleanup. NEVER removes data volumes.
# Prunes dangling images + old build cache, vacuums journald to JOURNALD_MAX.
# Usage: cleanup-disk.sh [--dry-run]
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "${SCRIPT_DIR}/../lib/common.sh"
load_env_file

DRY_RUN="${DRY_RUN:-false}"
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    -h|--help) echo "Usage: $0 [--dry-run]"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
  shift
done

disk_pct="$(df -Pm / 2>/dev/null | awk 'NR==2{gsub("%","",$5); print $5}' || true)"
disk_pct="$(num_or_zero "$disk_pct")"
if [ "$disk_pct" -ge "$DISK_WARN_PCT" ]; then
  log_warn "disk usage ${disk_pct}% >= ${DISK_WARN_PCT}% threshold"
else
  log_info "disk usage ${disk_pct}% (below ${DISK_WARN_PCT}% threshold)"
fi

actions=0

if have docker; then
  if [ "$DRY_RUN" = "true" ]; then
    printf '[dry-run] docker image prune -f\n' >&2
    printf '[dry-run] docker builder prune -f --filter until=168h\n' >&2
    actions=$((actions + 2))
  else
    if docker image prune -f >/dev/null 2>&1; then
      log_info "pruned dangling Docker images (volumes untouched)"
      actions=$((actions + 1))
    else
      log_warn "docker image prune skipped (daemon not available)"
    fi
    if docker builder prune -f --filter until=168h >/dev/null 2>&1; then
      log_info "pruned build cache older than 168h"
      actions=$((actions + 1))
    else
      log_warn "docker builder prune skipped"
    fi
  fi
else
  log_warn "docker not installed; skipping Docker prune"
fi

if have journalctl; then
  if [ "$DRY_RUN" = "true" ]; then
    printf '[dry-run] journalctl --vacuum-size=%s\n' "$JOURNALD_MAX" >&2
    actions=$((actions + 1))
  else
    if journalctl --vacuum-size="$JOURNALD_MAX" >/dev/null 2>&1; then
      log_info "journald vacuumed to ${JOURNALD_MAX}"
      actions=$((actions + 1))
    else
      log_warn "journalctl vacuum skipped (needs privileges or no journal)"
    fi
  fi
fi

if have apt-get && [ "$DRY_RUN" != "true" ]; then
  apt-get clean >/dev/null 2>&1 || true
  log_info "apt cache cleaned"
  actions=$((actions + 1))
elif [ "$DRY_RUN" = "true" ]; then
  printf '[dry-run] apt-get clean\n' >&2
  actions=$((actions + 1))
fi

# Explicitly never touch: data/ volumes, backups/, running containers.
log_info "cleanup complete (${actions} action(s)); data volumes untouched"
audit_log "cleanup-disk" "host" "cleanup complete, disk=${disk_pct}%" true
