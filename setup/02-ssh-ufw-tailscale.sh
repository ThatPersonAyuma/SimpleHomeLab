#!/usr/bin/env bash
# setup/02-ssh-ufw-tailscale.sh — Install Tailscale, harden OpenSSH, configure UFW.
# Lockout guard: PasswordAuthentication is only disabled after BOTH SSH keys and
# an up tailscale0 interface are verified. LAN SSH 22 is only closed under the
# same condition and only when KEEP_LAN_SSH_TEMP=false.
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

log_step "SSH / UFW / Tailscale"

ssh_keys_present() {
  local user home
  user="${SUDO_USER:-root}"
  if [ "$user" = "root" ]; then
    home="/root"
  else
    home="$(getent passwd "$user" 2>/dev/null | cut -d: -f6 || true)"
    [ -n "$home" ] || home="/home/${user}"
  fi
  [ -s "${home}/.ssh/authorized_keys" ] && return 0
  [ -s /root/.ssh/authorized_keys ] && return 0
  return 1
}

tailscale0_ok() {
  have ip || return 1
  ip -o link show tailscale0 >/dev/null 2>&1 || return 1
  ip -4 addr show dev tailscale0 2>/dev/null | grep -q 'inet ' || return 1
  return 0
}

# 1. Install Tailscale (idempotent).
if have tailscale; then
  log_info "tailscale already installed"
else
  if [ "$DRY_RUN" = "true" ]; then
    log_info "[dry-run] apt-get install tailscale (pkgs.tailscale.com)"
  else
    apt-get update -y
    apt-get install -y curl ca-certificates gnupg
    codename="$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-noble}")"
    install -d -m 0755 /usr/share/keyrings
    curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/${codename}.noarmor.gpg" \
      -o /usr/share/keyrings/tailscale-archive-keyring.gpg
    curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/${codename}.tailscale-keyring.list" \
      -o /etc/apt/sources.list.d/tailscale.list
    apt-get update -y
    apt-get install -y tailscale
  fi
fi
if have tailscale || [ "$DRY_RUN" = "true" ]; then
  run systemctl enable --now tailscaled
fi

# 2. OpenSSH hardening with lockout guard.
keys_ok=false
ts_ok=false
ssh_keys_present && keys_ok=true
tailscale0_ok && ts_ok=true

disable_pw="no"
if [ "$keys_ok" = "true" ] && [ "$ts_ok" = "true" ]; then
  disable_pw="yes"
else
  log_warn "lockout guard: keeping PasswordAuthentication yes (keys=${keys_ok}, tailscale0=${ts_ok})"
  log_warn "install SSH key, run 'sudo tailscale up', then re-run setup step 02"
fi

sshd_dropin="/etc/ssh/sshd_config.d/00-homelab-hardening.conf"
if [ "$DRY_RUN" = "true" ]; then
  log_info "[dry-run] write ${sshd_dropin} (PermitRootLogin no, PasswordAuthentication ${disable_pw})"
else
  mkdir -p /etc/ssh/sshd_config.d
  if [ -f /etc/ssh/sshd_config ] && ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
    log_warn "sshd_config has no Include for sshd_config.d; add it manually"
  fi
  tmp="$(mktemp)"
  cat > "$tmp" <<EOF
# Managed by /opt/homelab/setup/02-ssh-ufw-tailscale.sh
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication ${disable_pw}
PermitEmptyPasswords no
MaxAuthTries 4
X11Forwarding no
EOF
  prev=""
  if [ -f "$sshd_dropin" ]; then
    prev="$(mktemp)"
    cp -a "$sshd_dropin" "$prev"
  fi
  backup_file "$sshd_dropin"
  install -m 0644 "$tmp" "$sshd_dropin"
  rm -f "$tmp"
  if have sshd && ! sshd -t >/dev/null 2>&1; then
    if [ -n "$prev" ]; then cp -a "$prev" "$sshd_dropin"; else rm -f "$sshd_dropin"; fi
    rm -f "$prev"
    die "sshd -t failed; previous sshd config restored"
  fi
  rm -f "$prev"
  if have systemctl; then
    if ! systemctl reload ssh 2>/dev/null; then
      systemctl reload sshd 2>/dev/null || log_warn "could not reload sshd; reload manually"
    fi
  fi
  log_info "sshd hardening applied (PasswordAuthentication ${disable_pw})"
fi

# 3. UFW: default deny; SSH only on tailscale0 (and temporarily on LAN).
if ! have ufw && [ "$DRY_RUN" != "true" ]; then
  apt-get update -y
  apt-get install -y ufw
fi
if have ufw || [ "$DRY_RUN" = "true" ]; then
  run ufw --force default deny incoming
  run ufw --force default allow outgoing
  run ufw allow in on tailscale0 to any port 22 proto tcp
  if [ "$KEEP_LAN_SSH_TEMP" = "true" ]; then
    run ufw allow 22/tcp
  else
    if [ "$keys_ok" = "true" ] && [ "$ts_ok" = "true" ]; then
      run ufw --force delete allow 22/tcp
    else
      log_warn "KEEP_LAN_SSH_TEMP=false but keys/tailscale0 unverified; keeping LAN SSH 22 open"
      run ufw allow 22/tcp
    fi
  fi
  run ufw --force enable
  log_info "UFW configured; ports 8080/8081/4002 are NOT opened (loopback only)"
else
  log_warn "ufw not installed; skipping firewall configuration"
fi

# 4. Optional non-interactive Tailscale login. Auth key is never stored/logged.
if [ "$DRY_RUN" != "true" ] && have tailscale; then
  if ! tailscale status >/dev/null 2>&1; then
    if [ -n "${TS_AUTHKEY:-}" ]; then
      log_info "logging in to Tailscale with provided TS_AUTHKEY"
      tailscale up --authkey "$TS_AUTHKEY" --hostname "${TS_HOSTNAME:-$(hostname)}" || log_warn "tailscale up failed"
      unset TS_AUTHKEY
    else
      log_warn "Tailscale is not logged in. Run 'sudo tailscale up' (or re-run with TS_AUTHKEY in env), then re-run step 02."
    fi
  else
    log_info "Tailscale is logged in"
  fi
elif [ "$DRY_RUN" = "true" ]; then
  log_info "[dry-run] tailscale up (only if not already logged in; key supplied via TS_AUTHKEY env)"
fi

log_info "SSH/UFW/Tailscale step complete"
audit_log "setup-02" "host" "ssh hardening (PasswordAuthentication=${disable_pw}), ufw rules, tailscale install" true
