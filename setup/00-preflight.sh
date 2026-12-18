#!/usr/bin/env bash
# setup/00-preflight.sh — Read-only preflight checks. Changes nothing.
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

log_step "preflight (read-only)"

os="unknown"
[ -r /etc/os-release ] && os="$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-unknown}")"
kernel="$(uname -r 2>/dev/null || printf 'unknown')"
arch="$(uname -m 2>/dev/null || printf 'unknown')"
ram_mb="$(free -m 2>/dev/null | awk '/^Mem:/{print $2; exit}' || printf 0)"
ram_mb="$(num_or_zero "$ram_mb")"
disk_free_gb="$(df -Pm / 2>/dev/null | awk 'NR==2{print int($4/1024)}' || printf 0)"
disk_free_gb="$(num_or_zero "$disk_free_gb")"

log_info "OS         : ${os}"
log_info "Kernel     : ${kernel} (${arch})"
log_info "RAM        : ${ram_mb} MB (target ~5000 MB)"
log_info "Disk free  : ${disk_free_gb} GB (target >= 30 GB)"
log_info "Homelab    : ${HOMELAB_ROOT}"
[ "$(id -u)" -eq 0 ] && log_info "User       : root" || log_info "User       : $(id -un) (non-root; use sudo for steps 01-08)"

fail=0

if have python3; then
  log_info "Python 3   : $(python3 --version 2>&1)"
else
  log_error "Python 3 is required but not found"
  fail=$((fail + 1))
fi

if [ "$ram_mb" -lt 3500 ]; then
  log_warn "RAM ${ram_mb} MB is below the 5 GB target"
fi
if [ "$disk_free_gb" -lt 10 ]; then
  log_warn "Free disk ${disk_free_gb} GB is low for the target workload"
fi

for bin in tailscale docker caddy ufw sshd; do
  if have "$bin"; then
    log_info "binary     : ${bin} present"
  else
    log_info "binary     : ${bin} not installed yet"
  fi
done

# SSH key presence (no content printed).
ssh_user="${SUDO_USER:-$(id -un)}"
if [ "$ssh_user" = "root" ]; then
  ssh_home="/root"
else
  ssh_home="$(getent passwd "$ssh_user" 2>/dev/null | cut -d: -f6 || true)"
  [ -n "$ssh_home" ] || ssh_home="/home/${ssh_user}"
fi
if [ -s "${ssh_home}/.ssh/authorized_keys" ] || [ -s /root/.ssh/authorized_keys ]; then
  log_info "SSH keys   : authorized_keys present"
else
  log_warn "SSH keys   : no authorized_keys found for ${ssh_user}; install your Ed25519 key before step 02"
fi

if [ -e /swapfile ]; then
  log_info "Swapfile   : /swapfile exists"
else
  log_info "Swapfile   : not present (step 01 will create ${SWAP_SIZE_MB} MB)"
fi

if [ "$fail" -gt 0 ]; then
  die "preflight failed (${fail} blocking issue(s))"
fi
log_info "preflight OK"
