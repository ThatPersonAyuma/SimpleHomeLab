#!/usr/bin/env bash
# setup/03-docker.sh — Install Docker Engine + Compose v2, apply daemon.json.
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

log_step "Docker Engine"

if ! have docker; then
  if [ "$DRY_RUN" = "true" ]; then
    log_info "[dry-run] apt-get install -y docker.io docker-compose-v2"
  else
    apt-get update -y
    apt-get install -y docker.io docker-compose-v2
  fi
else
  log_info "docker already installed"
fi

src="${HOMELAB_ROOT}/config/daemon.json"
dst="/etc/docker/daemon.json"
changed=false
if [ ! -f "$src" ]; then
  die "missing ${src}"
fi
if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
  log_info "/etc/docker/daemon.json already up to date (live-restore + 10m x 3 logs)"
else
  if [ "$DRY_RUN" = "true" ]; then
    log_info "[dry-run] install ${dst} from ${src}"
    changed=true
  else
    mkdir -p /etc/docker
    backup_file "$dst"
    install -m 0644 "$src" "$dst"
    changed=true
  fi
fi

run systemctl enable --now docker
if [ "$changed" = "true" ]; then
  run systemctl restart docker
fi

if [ "$ADD_USER_TO_DOCKER_GROUP" = "true" ]; then
  if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
    log_warn "ADD_USER_TO_DOCKER_GROUP=true: adding ${SUDO_USER} to docker group (effective on next login)"
    run usermod -aG docker "${SUDO_USER}"
  else
    log_warn "ADD_USER_TO_DOCKER_GROUP=true but SUDO_USER is unset/root; not adding a user"
  fi
else
  log_info "ADD_USER_TO_DOCKER_GROUP=false (recommended): no user added to docker group"
fi

if [ "$DRY_RUN" != "true" ] && have docker; then
  docker --version 2>/dev/null || log_warn "docker --version failed"
fi

log_info "Docker step complete"
audit_log "setup-03" "host" "docker installed/configured (daemon.json applied)" true
