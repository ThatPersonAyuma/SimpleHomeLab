#!/usr/bin/env bash
# setup/01-base-hardening.sh — Dirs, journald cap, swap 2G, sysctl, unattended-upgrades.
# Idempotent; backs up files before overwriting.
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

log_step "base hardening"

# 1. Directory skeleton.
run mkdir -p \
  "${HOMELAB_ROOT}/config" "${HOMELAB_ROOT}/data" "${HOMELAB_ROOT}/backups" \
  "${HOMELAB_ROOT}/proxy/conf.d/public" "${HOMELAB_ROOT}/proxy/conf.d/private" \
  "${HOMELAB_ROOT}/apps" "${HOMELAB_ROOT}/scripts" "${HOMELAB_ROOT}/admin/wrapper" \
  "${HOMELAB_ROOT}/web/admin" "${HOMELAB_ROOT}/kernel-services"

# 2. journald cap.
write_file /etc/systemd/journald.conf.d/99-homelab.conf <<EOF
[Journal]
SystemMaxUse=${JOURNALD_MAX}
RuntimeMaxUse=64M
ForwardToSyslog=no
EOF
run systemctl restart systemd-journald || log_warn "journald restart failed/skipped"

# 3. sysctl swappiness for emergency swap buffer.
write_file /etc/sysctl.d/99-homelab.conf <<EOF
vm.swappiness=10
vm.vfs_cache_pressure=50
EOF
run sysctl --system >/dev/null || log_warn "sysctl --system failed/skipped"

# 4. Emergency swapfile (default 2 GB).
if [ ! -f /swapfile ]; then
  log_info "creating ${SWAP_SIZE_MB} MB swapfile at /swapfile"
  if [ "$DRY_RUN" = "true" ]; then
    printf '[dry-run] fallocate -l %sM /swapfile && chmod 600 && mkswap && swapon\n' "$SWAP_SIZE_MB" >&2
    printf '[dry-run] append /swapfile to /etc/fstab\n' >&2
  else
    if ! fallocate -l "${SWAP_SIZE_MB}M" /swapfile 2>/dev/null; then
      dd if=/dev/zero of=/swapfile bs=1M count="$SWAP_SIZE_MB" status=none
    fi
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
    swapon /swapfile
    if ! grep -q '^/swapfile[[:space:]]' /etc/fstab 2>/dev/null; then
      backup_file /etc/fstab
      printf '/swapfile none swap sw 0 0\n' >> /etc/fstab
    fi
    log_info "swapfile active"
  fi
else
  if swapon --show=NAME --noheadings 2>/dev/null | grep -q '^/swapfile$'; then
    log_info "swapfile already active"
  else
    run swapon /swapfile || log_warn "could not enable existing /swapfile"
  fi
fi

# 5. Unattended security upgrades without auto-reboot (kernel dev stability).
write_file /etc/apt/apt.conf.d/51homelab-unattended <<'EOF'
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF

log_info "base hardening complete"
audit_log "setup-01" "host" "base hardening applied" true
