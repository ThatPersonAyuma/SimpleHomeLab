#!/usr/bin/env bash
# scripts/backup-config.sh — Snapshot SQLite DBs + config archive, retention 5.
# Excludes admin-wrapper.env (token) and never includes data/ raw volumes.
# Usage: backup-config.sh [--dry-run]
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

RETENTION="${BACKUP_RETENTION:-5}"
is_uint "$RETENTION" || RETENTION=5
[ "$RETENTION" -ge 1 ] || RETENTION=1

BDIR="${HOMELAB_ROOT}/backups"
TS="$(date -u +%Y%m%dT%H%M%SZ)"
DEST="${BDIR}/config-${TS}.tar.gz"

prune_backups() {
  local files count del i f
  [ -d "$BDIR" ] || return 0
  files="$(find "$BDIR" -maxdepth 1 -type f -name 'config-*.tar.gz' 2>/dev/null | sort)"
  [ -n "$files" ] || return 0
  count="$(printf '%s\n' "$files" | grep -c . || true)"
  [ "$count" -gt "$RETENTION" ] || return 0
  del=$(( count - RETENTION ))
  log_info "retention ${RETENTION}: pruning ${del} old backup(s)"
  i=0
  printf '%s\n' "$files" | while IFS= read -r f; do
    i=$((i + 1))
    if [ "$i" -le "$del" ]; then
      if [ "$DRY_RUN" = "true" ]; then
        log_info "[dry-run] prune old backup ${f}"
      else
        rm -f "$f"
        log_info "pruned old backup ${f}"
      fi
    fi
  done
}

if [ "$DRY_RUN" = "true" ]; then
  log_info "[dry-run] create ${DEST} (config, proxy, apps compose/route, web/admin, admin/wrapper, sqlite snapshots, PostgreSQL dump if running)"
  prune_backups
  exit 0
fi

mkdir -p "$BDIR"
STAGE="$(mktemp -d)"
cleanup_stage() { rm -rf "$STAGE"; }
trap cleanup_stage EXIT

mkdir -p "${STAGE}/config" "${STAGE}/sqlite" "${STAGE}/apps" "${STAGE}/proxy" "${STAGE}/web" "${STAGE}/admin"

# Configuration (token file and DB master credential excluded).
if [ -d "${HOMELAB_ROOT}/config" ]; then
  cp -a "${HOMELAB_ROOT}/config/." "${STAGE}/config/"
  rm -f "${STAGE}/config/admin-wrapper.env" "${STAGE}/config/database/postgres.env"
fi

# Proxy drop-ins + generated Caddyfile.
if [ -d "${HOMELAB_ROOT}/proxy" ]; then
  cp -a "${HOMELAB_ROOT}/proxy/." "${STAGE}/proxy/"
fi

# App compose/route/env (no images or data).
for dir in "${HOMELAB_ROOT}"/apps/*/; do
  [ -d "$dir" ] || continue
  name="$(basename "$dir")"
  mkdir -p "${STAGE}/apps/${name}"
  for f in docker-compose.yml caddy-route.caddy .env; do
    [ -f "${dir}${f}" ] && cp -a "${dir}${f}" "${STAGE}/apps/${name}/${f}"
  done
done

# Static dashboard + wrapper source.
if [ -d "${HOMELAB_ROOT}/web/admin" ]; then
  cp -a "${HOMELAB_ROOT}/web/admin" "${STAGE}/web/admin"
fi
if [ -d "${HOMELAB_ROOT}/admin/wrapper" ]; then
  cp -a "${HOMELAB_ROOT}/admin/wrapper" "${STAGE}/admin/wrapper"
  rm -rf "${STAGE}/admin/wrapper/__pycache__" "${STAGE}/admin/wrapper/tests/__pycache__"
fi

# Consistent SQLite snapshots via python3 sqlite3 backup API.
db_count=0
if [ -d "${HOMELAB_ROOT}/data" ]; then
  for db in $(find "${HOMELAB_ROOT}/data" -maxdepth 3 -type f -name '*.db' 2>/dev/null); do
    rel="${db#${HOMELAB_ROOT}/}"
    out="${STAGE}/sqlite/${rel//\//__}"
    if python3 - "$db" "$out" <<'PY'
import sqlite3
import sys

src = sqlite3.connect("file:" + sys.argv[1] + "?mode=ro", uri=True)
dst = sqlite3.connect(sys.argv[2])
try:
    src.backup(dst)
finally:
    dst.close()
    src.close()
PY
    then
      db_count=$((db_count + 1))
    else
      log_warn "sqlite backup failed for ${db}; copying raw file"
      cp -a "$db" "$out"
      db_count=$((db_count + 1))
    fi
  done
fi

# Shared PostgreSQL logical dump (all roles/databases) when the stack is up.
db_dump="skipped"
db_env="${HOMELAB_ROOT}/config/database/postgres.env"
db_container="$(read_env_value "$db_env" DB_CONTAINER)"
db_container="${db_container:-homelab-postgres}"
db_admin="$(read_env_value "$db_env" POSTGRES_ADMIN_USER)"
db_admin="${db_admin:-homelab_admin}"
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 \
  && [ "$(docker inspect -f '{{.State.Running}}' "$db_container" 2>/dev/null || true)" = "true" ]; then
  mkdir -p "${STAGE}/database"
  dump_tmp="${STAGE}/database/postgres.sql.gz"
  if docker exec "$db_container" pg_dumpall -U "$db_admin" --clean --if-exists 2>/dev/null | gzip -c > "$dump_tmp"; then
    db_dump="included"
  else
    rm -f "$dump_tmp"
    log_warn "PostgreSQL dump failed for ${db_container}; continuing without DB dump"
    db_dump="failed"
  fi
else
  log_warn "PostgreSQL container ${db_container} not running; continuing without DB dump"
fi

# Atomic archive write (mode 600 — may include app .env credentials).
TMP="${DEST}.tmp"
tar -czf "$TMP" -C "$STAGE" .
chmod 600 "$TMP"
mv -f "$TMP" "$DEST"
log_info "backup written: ${DEST} (${db_count} sqlite snapshot(s), postgres dump ${db_dump})"

prune_backups
audit_log "backup-config" "config-${TS}.tar.gz" "backup created with ${db_count} sqlite snapshot(s); postgres dump ${db_dump}" true
