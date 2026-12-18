#!/usr/bin/env bash
# scripts/database-admin.sh — Safe administration for the shared PostgreSQL 16
# (Debian bookworm) container used by all apps.
#
# Contract: every command supports --json and emits one JSON object:
#   {"ok":true|false,"action":"...","target":"...","message":"...","data":{...}}
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "${SCRIPT_DIR}/../lib/common.sh"
load_env_file

JSON=false
DRY_RUN="${DRY_RUN:-false}"
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --json) JSON=true ;;
    --dry-run) DRY_RUN=true ;;
    -h|--help) ARGS+=("--help") ;;
    *) ARGS+=("$1") ;;
  esac
  shift
done
if [ "${#ARGS[@]}" -gt 0 ]; then set -- "${ARGS[@]}"; else set --; fi

usage() {
  cat <<'EOF'
Usage: database-admin.sh <command> [args] [--json] [--dry-run]

Commands:
  status                 Show shared PostgreSQL container/engine/app DB status
  ensure <app>           Provision/repair role + database app_<app>, sync creds
                         into apps/<app>/.env (DB_MODE=postgres)
  rotate <app>           Generate a new app DB password, update PostgreSQL and
                         apps/<app>/.env (restart/deploy app to apply)
  selftest [--json]      Verify admin login, role policy, app DB isolation
EOF
}

# ---------------------------------------------------------------------------
# Settings / Helpers
# ---------------------------------------------------------------------------
DB_ENV_FILE="${DB_ENV_FILE:-${HOMELAB_ROOT}/config/database/postgres.env}"
DB_CONTAINER="${DB_CONTAINER:-$(read_env_value "$DB_ENV_FILE" DB_CONTAINER)}"
DB_CONTAINER="${DB_CONTAINER:-homelab-postgres}"
DB_ADMIN_USER="${DB_ADMIN_USER:-$(read_env_value "$DB_ENV_FILE" POSTGRES_ADMIN_USER)}"
DB_ADMIN_USER="${DB_ADMIN_USER:-homelab_admin}"
DB_ADMIN_DB="${DB_ADMIN_DB:-$(read_env_value "$DB_ENV_FILE" POSTGRES_ADMIN_DB)}"
DB_ADMIN_DB="${DB_ADMIN_DB:-homelab_admin}"

APP_DB_PREFIX="app_"
APP_DB_HOST="homelab-postgres"
APP_DB_PORT="5432"

json_result() {
  printf '{"ok":%s,"action":"%s","target":"%s","message":"%s","data":%s}\n' \
    "$1" "$(json_escape "$2")" "$(json_escape "$3")" "$(json_escape "$4")" "$5"
}

succeed() {
  local action="$1" target="$2" message="$3" data="${4:-{}}"
  audit_log "$action" "$target" "$message" true
  if [ "$JSON" = "true" ]; then
    json_result true "$action" "$target" "$message" "$data"
  else
    printf '%s\n' "$message"
  fi
}

fail() {
  local action="$1" target="$2" message="$3"
  audit_log "$action" "$target" "$message" false
  if [ "$JSON" = "true" ]; then
    json_result false "$action" "$target" "$message" "{}"
  else
    log_error "$message"
  fi
  exit 1
}

v_app() {
  local v="$1"
  [ -n "$v" ] && [ "${#v}" -le 58 ] || return 1
  case "$v" in [a-z0-9]*) ;; *) return 1 ;; esac
  case "$v" in *[!a-z0-9_-]*) return 1 ;; esac
}

is_safe_password() {
  local v="$1"
  [ "${#v}" -ge 16 ] && [ "${#v}" -le 128 ] || return 1
  case "$v" in *[!A-Za-z0-9._~-]*) return 1 ;; esac
}

psql_admin_out() {
  local db="$1"; shift
  docker exec -i "$DB_CONTAINER" psql -X -q -v ON_ERROR_STOP=1 -U "$DB_ADMIN_USER" -d "$db" "$@"
}

psql_admin_exec() {
  local db="$1"; shift
  docker exec -i "$DB_CONTAINER" psql -X -q -v ON_ERROR_STOP=1 -U "$DB_ADMIN_USER" -d "$db" "$@" >/dev/null
}

require_db_ready() {
  [ "$DRY_RUN" = "true" ] && return 0
  have docker || fail "database" "$DB_CONTAINER" "docker is not installed"
  docker info >/dev/null 2>&1 || fail "database" "$DB_CONTAINER" "docker daemon is not available"

  local state health
  state="$(docker inspect -f '{{.State.Status}}' "$DB_CONTAINER" 2>/dev/null || true)"
  health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$DB_CONTAINER" 2>/dev/null || true)"
  [ "$state" = "running" ] || fail "database" "$DB_CONTAINER" "database container ${DB_CONTAINER} is not running (state=${state:-missing})"
  if [ "$health" != "healthy" ] && [ "$health" != "none" ]; then
    fail "database" "$DB_CONTAINER" "database container is not healthy (health=${health})"
  fi
  psql_admin_out "$DB_ADMIN_DB" -At -c 'SELECT 1' >/dev/null 2>&1 \
    || fail "database" "$DB_CONTAINER" "cannot connect as PostgreSQL admin ${DB_ADMIN_USER}"
}

# ---------------------------------------------------------------------------
# Provisioning & .env sync
# ---------------------------------------------------------------------------
provision_identity() {
  local role="$1" db="$2" pw="$3"

  psql_admin_exec "$DB_ADMIN_DB" -v role="$role" -v db="$db" -v pw="$pw" <<'SQL'
SELECT format(
  'CREATE ROLE %I LOGIN CREATEDB CONNECTION LIMIT 20 NOSUPERUSER NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD %L',
  :'role', :'pw'
)
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'role')
\gexec

ALTER ROLE :"role" WITH LOGIN CREATEDB CONNECTION LIMIT 20
  NOSUPERUSER NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'pw';

SELECT format('CREATE DATABASE %I OWNER %I', :'db', :'role')
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'db')
\gexec

ALTER DATABASE :"db" OWNER TO :"role";
SQL

  psql_admin_exec "$db" -v role="$role" -v db="$db" <<'SQL'
REVOKE ALL ON DATABASE :"db" FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE :"db" TO :"role";
REVOKE ALL ON SCHEMA public FROM PUBLIC;
ALTER SCHEMA public OWNER TO :"role";
GRANT ALL ON SCHEMA public TO :"role";
SQL
}

update_app_db_env() {
  local file="$1" db="$2" role="$3" pw="$4" tmp line
  local fmode=0 fhost=0 fport=0 fname=0 fuser=0 fpass=0 fssl=0

  [ -f "$file" ] || return 1
  tmp="$(mktemp)"
  chmod 600 "$tmp" 2>/dev/null || true

  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      DB_MODE=*) printf 'DB_MODE=postgres\n'; fmode=1 ;;
      DB_HOST=*) printf 'DB_HOST=%s\n' "$APP_DB_HOST"; fhost=1 ;;
      DB_PORT=*) printf 'DB_PORT=%s\n' "$APP_DB_PORT"; fport=1 ;;
      DB_NAME=*) printf 'DB_NAME=%s\n' "$db"; fname=1 ;;
      DB_USER=*) printf 'DB_USER=%s\n' "$role"; fuser=1 ;;
      DB_PASSWORD=*) printf 'DB_PASSWORD=%s\n' "$pw"; fpass=1 ;;
      DB_SSLMODE=*) printf 'DB_SSLMODE=disable\n'; fssl=1 ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$file" > "$tmp"

  [ "$fmode" -eq 1 ] || printf 'DB_MODE=postgres\n' >> "$tmp"
  [ "$fhost" -eq 1 ] || printf 'DB_HOST=%s\n' "$APP_DB_HOST" >> "$tmp"
  [ "$fport" -eq 1 ] || printf 'DB_PORT=%s\n' "$APP_DB_PORT" >> "$tmp"
  [ "$fname" -eq 1 ] || printf 'DB_NAME=%s\n' "$db" >> "$tmp"
  [ "$fuser" -eq 1 ] || printf 'DB_USER=%s\n' "$role" >> "$tmp"
  [ "$fpass" -eq 1 ] || printf 'DB_PASSWORD=%s\n' "$pw" >> "$tmp"
  [ "$fssl" -eq 1 ] || printf 'DB_SSLMODE=disable\n' >> "$tmp"

  if cmp -s "$tmp" "$file"; then rm -f "$tmp"; return 0; fi
  if [ "$DRY_RUN" = "true" ]; then
    log_info "[dry-run] update database settings in ${file}"
    rm -f "$tmp"; return 0
  fi

  backup_file "$file"
  cat "$tmp" > "$file"
  chmod 600 "$file" 2>/dev/null || true
  rm -f "$tmp"
  log_info "updated database settings in ${file} (mode 600; password hidden)"
}

# ---------------------------------------------------------------------------
# Commands: status, ensure, rotate
# ---------------------------------------------------------------------------
build_apps_json() {
  local first=1 dir app envf mode dname duser spath
  printf '['
  for dir in "${HOMELAB_ROOT}"/apps/*/; do
    [ -d "$dir" ] || continue
    app="$(basename "$dir")"
    [ "$app" = "app-template" ] && continue
    envf="${dir}.env"
    mode="$(read_env_value "$envf" DB_MODE)"; mode="${mode:-sqlite}"
    dname="$(read_env_value "$envf" DB_NAME)"
    duser="$(read_env_value "$envf" DB_USER)"
    spath="$(read_env_value "$envf" SQLITE_PATH)"; spath="${spath:-/data/app.db}"
    [ "$first" -eq 1 ] && first=0 || printf ','
    printf '{"app":"%s","db_mode":"%s","db_name":"%s","db_user":"%s","sqlite_path":"%s"}' \
      "$(json_escape "$app")" "$(json_escape "$mode")" "$(json_escape "$dname")" \
      "$(json_escape "$duser")" "$(json_escape "$spath")"
  done
  printf ']'
}

cmd_status() {
  local docker_avail=false state="missing" health="unknown" db_ready=false
  local version="" admin_super=false roles_json="[]" dbs_json="[]" apps_json data

  if have docker && docker info >/dev/null 2>&1; then
    docker_avail=true
    state="$(docker inspect -f '{{.State.Status}}' "$DB_CONTAINER" 2>/dev/null || echo missing)"
    health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$DB_CONTAINER" 2>/dev/null || echo unknown)"
  fi

  if [ "$state" = "running" ] && psql_admin_out "$DB_ADMIN_DB" -At -c 'SELECT 1' >/dev/null 2>&1; then
    db_ready=true
    version="$(psql_admin_out "$DB_ADMIN_DB" -At -c 'SHOW server_version;' 2>/dev/null | head -n 1 || true)"
    [ "$(psql_admin_out "$DB_ADMIN_DB" -At -c 'SELECT rolsuper FROM pg_roles WHERE rolname = current_user;' 2>/dev/null | head -n 1 || true)" = "t" ] && admin_super=true
    roles_json="$(psql_admin_out "$DB_ADMIN_DB" -At -c "SELECT COALESCE(json_agg(row_to_json(r) ORDER BY r.role), '[]'::json) FROM (SELECT rolname AS role, rolcanlogin AS login, rolcreatedb AS createdb, rolsuper AS superuser, rolconnlimit AS connection_limit FROM pg_roles WHERE left(rolname, 4) = 'app_') r;" 2>/dev/null | head -n 1 || echo '[]')"
    dbs_json="$(psql_admin_out "$DB_ADMIN_DB" -At -c "SELECT COALESCE(json_agg(row_to_json(d) ORDER BY d.database), '[]'::json) FROM (SELECT datname AS database, pg_get_userbyid(datdba) AS owner, CASE WHEN datacl IS NULL THEN false ELSE NOT EXISTS (SELECT 1 FROM aclexplode(datacl) a WHERE a.grantee = 0 AND a.privilege_type = 'CONNECT') END AS public_connect_revoked FROM pg_database WHERE left(datname, 4) = 'app_') d;" 2>/dev/null | head -n 1 || echo '[]')"
  fi

  apps_json="$(build_apps_json)"
  data="$(printf '{"available":%s,"docker_available":%s,"container":"%s","state":"%s","health":"%s","version":"%s","admin_user":"%s","admin_database":"%s","admin_superuser":%s,"roles":%s,"databases":%s,"apps":%s}' \
    "$db_ready" "$docker_avail" "$(json_escape "$DB_CONTAINER")" "$(json_escape "$state")" \
    "$(json_escape "$health")" "$(json_escape "$version")" "$(json_escape "$DB_ADMIN_USER")" \
    "$(json_escape "$DB_ADMIN_DB")" "$admin_super" "$roles_json" "$dbs_json" "$apps_json")"

  if [ "$JSON" = "true" ]; then
    succeed "database-status" "$DB_CONTAINER" "database status collected" "$data"
  else
    printf 'Container       : %s (state=%s health=%s)\n' "$DB_CONTAINER" "$state" "$health"
    printf 'PostgreSQL      : %s (ready=%s admin=%s superuser=%s)\n' "${version:-unknown}" "$db_ready" "$DB_ADMIN_USER" "$admin_super"
    printf 'App roles       : %s\n' "$roles_json"
    printf 'App databases   : %s\n' "$dbs_json"
    printf 'Apps            : %s\n' "$apps_json"
  fi
}

ensure_app_database() {
  local app="$1" rotate="$2" action="database-ensure"
  [ "$rotate" = "true" ] && action="database-rotate"

  v_app "$app" || fail "$action" "$app" "invalid app name (use ^[a-z0-9][a-z0-9_-]*$, max 58 chars)"
  local role="${APP_DB_PREFIX}${app}" db="${APP_DB_PREFIX}${app}"
  local app_dir="${HOMELAB_ROOT}/apps/${app}" envf="${HOMELAB_ROOT}/apps/${app}/.env"
  local existing_pw pw rotated=false data

  [ -d "$app_dir" ] || fail "$action" "$app" "app directory not found: apps/${app}"
  [ -f "$envf" ] || fail "$action" "$app" "missing apps/${app}/.env (create the app first)"

  if [ "$DRY_RUN" = "true" ]; then
    data="$(printf '{"app":"%s","role":"%s","database":"%s","db_mode":"postgres","dry_run":true,"password_rotated":%s}' \
      "$(json_escape "$app")" "$(json_escape "$role")" "$(json_escape "$db")" "$rotate")"
    succeed "$action" "$app" "[dry-run] would provision PostgreSQL role/database ${db} and sync apps/${app}/.env" "$data"
    return 0
  fi

  require_db_ready
  existing_pw="$(read_env_value "$envf" DB_PASSWORD)"
  if [ "$rotate" = "true" ]; then
    pw="$(gen_secret_hex 24)"; rotated=true
  elif [ -n "$existing_pw" ]; then
    is_safe_password "$existing_pw" || fail "$action" "$app" "DB_PASSWORD in apps/${app}/.env has unsupported characters/length; run rotate"
    pw="$existing_pw"
  else
    pw="$(gen_secret_hex 24)"
  fi

  provision_identity "$role" "$db" "$pw" || fail "$action" "$app" "failed to provision PostgreSQL role/database ${db}"
  update_app_db_env "$envf" "$db" "$role" "$pw" || fail "$action" "$app" "failed to update apps/${app}/.env with database settings"
  unset pw existing_pw

  data="$(printf '{"app":"%s","role":"%s","database":"%s","host":"%s","port":%s,"db_mode":"postgres","password_rotated":%s}' \
    "$(json_escape "$app")" "$(json_escape "$role")" "$(json_escape "$db")" "$APP_DB_HOST" "$APP_DB_PORT" "$rotated")"
  if [ "$rotate" = "true" ]; then
    succeed "$action" "$app" "rotated PostgreSQL password for ${role}; apps/${app}/.env synced (restart/deploy app to apply)" "$data"
  else
    succeed "$action" "$app" "PostgreSQL role/database ready for ${app}: ${role}/${db}; apps/${app}/.env synced (mode 600)" "$data"
  fi
}

# ---------------------------------------------------------------------------
# selftest
# ---------------------------------------------------------------------------
SELFTEST_SUFFIX=""
SELFTEST_CREATED=false

selftest_cleanup() {
  [ "$SELFTEST_CREATED" = "true" ] || return 0
  SELFTEST_CREATED=false
  local s="$SELFTEST_SUFFIX"
  psql_admin_exec "$DB_ADMIN_DB" <<SQL >/dev/null 2>&1 || true
DROP DATABASE IF EXISTS "hl_selftest_a_${s}" WITH (FORCE);
DROP DATABASE IF EXISTS "hl_selftest_b_${s}" WITH (FORCE);
DROP ROLE IF EXISTS "hl_selftest_a_${s}";
DROP ROLE IF EXISTS "hl_selftest_b_${s}";
SQL
}

cmd_selftest() {
  local action="database-selftest"
  if [ "$DRY_RUN" = "true" ]; then
    succeed "$action" "$DB_CONTAINER" "[dry-run] would verify admin login, app role policy, and temporary cross-database isolation" '{"dry_run":true}'
    return 0
  fi

  require_db_ready
  local version super bad_roles leak_dbs suffix role_a role_b db_a db_b pw_a pw_b
  local temp_createdb cross_out cross_rc=0 leftovers data

  version="$(psql_admin_out "$DB_ADMIN_DB" -At -c 'SHOW server_version;' | head -n 1 || true)"
  super="$(psql_admin_out "$DB_ADMIN_DB" -At -c 'SELECT rolsuper FROM pg_roles WHERE rolname = current_user;' | head -n 1 || true)"
  [ "$super" = "t" ] || fail "$action" "$DB_CONTAINER" "admin role ${DB_ADMIN_USER} is not a PostgreSQL superuser"

  bad_roles="$(psql_admin_out "$DB_ADMIN_DB" -At -c "SELECT count(*) FROM pg_roles WHERE left(rolname, 4) = 'app_' AND (rolsuper OR NOT rolcreatedb OR NOT rolcanlogin);" | head -n 1 || true)"
  [ "${bad_roles:-1}" = "0" ] || fail "$action" "$DB_CONTAINER" "existing app roles violate policy (expected LOGIN+CREATEDB, no superuser)"

  leak_dbs="$(psql_admin_out "$DB_ADMIN_DB" -At -c "SELECT count(*) FROM pg_database d WHERE left(datname, 4) = 'app_' AND (d.datacl IS NULL OR EXISTS (SELECT 1 FROM aclexplode(d.datacl) a WHERE a.grantee = 0 AND a.privilege_type IN ('CONNECT', 'TEMPORARY')));" | head -n 1 || true)"
  [ "${leak_dbs:-1}" = "0" ] || fail "$action" "$DB_CONTAINER" "existing app databases still grant PUBLIC CONNECT/TEMP"

  suffix="$(date +%s)$$"
  SELFTEST_SUFFIX="$suffix"
  role_a="hl_selftest_a_${suffix}"; db_a="$role_a"
  role_b="hl_selftest_b_${suffix}"; db_b="$role_b"
  pw_a="$(gen_secret_hex 24)"
  pw_b="$(gen_secret_hex 24)"
  SELFTEST_CREATED=true
  trap selftest_cleanup EXIT

  provision_identity "$role_a" "$db_a" "$pw_a" && provision_identity "$role_b" "$db_b" "$pw_b" \
    || fail "$action" "$DB_CONTAINER" "failed to provision temporary isolation-test databases"

  # Direct heredoc avoids psql -c variable expansion bugs
  temp_createdb="$(psql_admin_out "$DB_ADMIN_DB" -At <<SQL | head -n 1 || true
SELECT rolcreatedb FROM pg_roles WHERE rolname = '${role_a}';
SQL
)"
  [ "$temp_createdb" = "t" ] || fail "$action" "$DB_CONTAINER" "app role is missing CREATEDB (got: ${temp_createdb:-empty})"

  docker exec -e PGPASSWORD="$pw_a" "$DB_CONTAINER" \
    psql -X -q -h 127.0.0.1 -U "$role_a" -d "$db_a" -At -c 'SELECT 1' >/dev/null 2>&1 \
    || fail "$action" "$DB_CONTAINER" "app role could not connect to its own database"

  cross_out="$(docker exec -e PGPASSWORD="$pw_a" "$DB_CONTAINER" \
    psql -X -q -h 127.0.0.1 -U "$role_a" -d "$db_b" -At -c 'SELECT 1' 2>&1)" || cross_rc=$?
  [ "$cross_rc" -ne 0 ] || fail "$action" "$DB_CONTAINER" "isolation failed: one app role connected to another app database"
  case "$cross_out" in
    *"permission denied"*) ;;
    *) fail "$action" "$DB_CONTAINER" "cross-database probe failed unexpectedly (not a permission denial)" ;;
  esac

  selftest_cleanup
  trap - EXIT

  leftovers="$(psql_admin_out "$DB_ADMIN_DB" -At <<SQL | head -n 1 || true
SELECT (SELECT count(*) FROM pg_database WHERE datname IN ('${db_a}', '${db_b}'))
     + (SELECT count(*) FROM pg_roles WHERE rolname IN ('${role_a}', '${role_b}'));
SQL
)"
  [ "${leftovers:-1}" = "0" ] || fail "$action" "$DB_CONTAINER" "temporary isolation-test objects were not fully cleaned up (leftovers=${leftovers:-unknown})"

  unset pw_a pw_b
  data="$(printf '{"version":"%s","admin_superuser":true,"app_roles_policy":true,"app_databases_private":true,"isolation":true,"own_connection":true,"cross_connection_blocked":true,"cleanup":true}' \
    "$(json_escape "$version")")"
  succeed "$action" "$DB_CONTAINER" "PostgreSQL selftest passed (admin superuser, app role policy, PUBLIC revoked, cross-app isolation, cleanup)" "$data"
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
CMD="${1:-}"
if [ "$CMD" = "--help" ] || [ -z "$CMD" ]; then usage; exit 0; fi
shift || true

case "$CMD" in
  status) cmd_status ;;
  ensure) [ -n "${1:-}" ] || fail "database-ensure" "" "missing app name"; ensure_app_database "$1" "false" ;;
  rotate) [ -n "${1:-}" ] || fail "database-rotate" "" "missing app name"; ensure_app_database "$1" "true" ;;
  selftest) cmd_selftest ;;
  *) fail "$CMD" "" "unknown command: ${CMD}" ;;
esac