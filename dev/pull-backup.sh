#!/usr/bin/env bash
# dev/pull-backup.sh — Pull server config/SQLite backup archives to the dev device.
# Server archives live in /opt/homelab/backups/config-*.tar.gz (mode 600).
# Usage: ./dev/pull-backup.sh [--dry-run] [--dest DIR]
# Bash 3.2+ compatible.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/common.sh
. "${ROOT}/lib/common.sh"
load_env_file

DRY_RUN="false"
DEST="${ROOT}/backups/pulled"

usage() {
  cat <<'EOF'
Usage: pull-backup.sh [--dry-run] [--dest DIR]

  --dry-run     Print the rsync command only.
  --dest DIR    Local destination (default: <repo>/backups/pulled).
  -h, --help    Show this help.

Environment / config/homelab.env:
  SERVER_HOST, SERVER_USER, SERVER_PORT (default 22)
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN="true" ;;
    --dest)
      shift
      [ $# -gt 0 ] || die "--dest requires a directory"
      DEST="$1"
      ;;
    --dest=*) DEST="${1#--dest=}" ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
  shift
done

[ -n "$SERVER_HOST" ] || die "SERVER_HOST is empty; copy config/homelab.env.example to config/homelab.env and set SERVER_HOST"
[ -n "$SERVER_USER" ] || die "SERVER_USER is empty; copy config/homelab.env.example to config/homelab.env and set SERVER_USER"
is_uint "$SERVER_PORT" || die "SERVER_PORT must be an integer"
command -v rsync >/dev/null 2>&1 || die "rsync is required on the dev device"
command -v ssh >/dev/null 2>&1 || die "ssh is required on the dev device"

REMOTE="${SERVER_USER}@${SERVER_HOST}"
SSH_OPTS="-p ${SERVER_PORT} -o BatchMode=yes -o ConnectTimeout=10"

RSYNC_CMD=(
  rsync -az --partial --human-readable --itemize-changes
  -e "ssh ${SSH_OPTS}"
  --include "config-*.tar.gz"
  --exclude "*"
  "${REMOTE}:/opt/homelab/backups/"
  "${DEST}/"
)

log_info "pull backups: ${REMOTE}:/opt/homelab/backups/config-*.tar.gz -> ${DEST}/"
if [ "$DRY_RUN" = "true" ]; then
  printf '[dry-run] ' >&2
  printf '%q ' "${RSYNC_CMD[@]}" >&2
  printf '\n' >&2
else
  mkdir -p "$DEST"
  "${RSYNC_CMD[@]}"
  newest="$(find "$DEST" -maxdepth 1 -type f -name 'config-*.tar.gz' 2>/dev/null | sort | tail -n 1 || true)"
  if [ -n "$newest" ]; then
    log_info "newest local backup: ${newest}"
    if tar -tzf "$newest" >/dev/null 2>&1; then
      log_info "archive integrity check: OK"
    else
      log_warn "archive integrity check failed: ${newest}"
    fi
  else
    log_warn "no backup archives found in ${DEST}"
  fi
fi

log_info "pull-backup finished"
