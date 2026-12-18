#!/usr/bin/env bash
# setup/06-timers.sh — Install systemd timers for cleanup + backup.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "${SCRIPT_DIR}/../lib/common.sh"
load_env_file

DRY_RUN="${DRY_RUN:-false}"
for a in "$@"; do
  case "$a" in
    --dry-run) DRY_RUN=true ;;
    -h|--help) echo "Usage: $0 [--dry-run]"; exit 0 ;;
    *) die "unknown argument: $a" ;;
  esac
done
require_root

log_step "systemd timers"

install_unit() {
  local name="$1" src dst
  src="${HOMELAB_ROOT}/config/systemd/${name}"
  dst="/etc/systemd/system/${name}"
  if [ ! -f "$src" ]; then
    log_warn "missing unit file: ${src}"
    return 0
  fi
  if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
    log_info "unit ${name} up to date"
    return 0
  fi
  if [ "$DRY_RUN" = "true" ]; then
    log_info "[dry-run] install ${dst}"
    return 0
  fi
  backup_file "$dst"
  install -m 0644 "$src" "$dst"
  log_info "installed ${dst}"
}

install_unit homelab-cleanup.service
install_unit homelab-cleanup.timer
install_unit homelab-backup.service
install_unit homelab-backup.timer

if [ "$DRY_RUN" = "true" ]; then
  log_info "[dry-run] systemctl daemon-reload"
  log_info "[dry-run] systemctl enable --now homelab-cleanup.timer homelab-backup.timer"
else
  systemctl daemon-reload
  systemctl enable --now homelab-cleanup.timer homelab-backup.timer
  log_info "timers enabled: homelab-cleanup.timer, homelab-backup.timer"
fi

log_info "Timers step complete"
audit_log "setup-06" "host" "cleanup/backup timers installed" true
