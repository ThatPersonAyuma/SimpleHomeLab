#!/usr/bin/env bash
# lib/common.sh — Shared helpers for /opt/homelab scripts.
# Sourced by setup.sh, setup/*.sh, and scripts/*.sh. Never executed directly.
# Must remain safe on Bash 3.2+ (dev device) even though server uses Bash 5.

# ---------------------------------------------------------------------------
# Root discovery (repo root on dev, /opt/homelab on server)
# ---------------------------------------------------------------------------
if [ -n "${HOMELAB_ROOT:-}" ]; then
  :
else
  _hl_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  HOMELAB_ROOT="$(cd "${_hl_lib_dir}/.." && pwd)"
  unset _hl_lib_dir
fi
export HOMELAB_ROOT

HOMELAB_ENV_FILE="${HOMELAB_ENV_FILE:-${HOMELAB_ROOT}/config/homelab.env}"
ADMIN_WRAPPER_ENV_FILE="${ADMIN_WRAPPER_ENV_FILE:-${HOMELAB_ROOT}/config/admin-wrapper.env}"
export HOMELAB_ENV_FILE ADMIN_WRAPPER_ENV_FILE

# ---------------------------------------------------------------------------
# Safe defaults (overridden by config/homelab.env when present)
# ---------------------------------------------------------------------------
RAM_APP_BUDGET_MB="${RAM_APP_BUDGET_MB:-2560}"
DISK_WARN_PCT="${DISK_WARN_PCT:-80}"
BACKUP_RETENTION="${BACKUP_RETENTION:-5}"
SWAP_SIZE_MB="${SWAP_SIZE_MB:-2048}"
JOURNALD_MAX="${JOURNALD_MAX:-200M}"
DOCKER_LOG_MAX_SIZE="${DOCKER_LOG_MAX_SIZE:-10m}"
DOCKER_LOG_MAX_FILE="${DOCKER_LOG_MAX_FILE:-3}"

SERVER_HOST="${SERVER_HOST:-}"
SERVER_USER="${SERVER_USER:-}"
SERVER_PORT="${SERVER_PORT:-22}"

KEEP_LAN_SSH_TEMP="${KEEP_LAN_SSH_TEMP:-true}"
ADD_USER_TO_DOCKER_GROUP="${ADD_USER_TO_DOCKER_GROUP:-false}"

TS_FUNNEL_PORT="${TS_FUNNEL_PORT:-443}"
TS_SERVE_PORT="${TS_SERVE_PORT:-8443}"
CADDY_PUBLIC_PORT="${CADDY_PUBLIC_PORT:-8080}"
CADDY_PRIVATE_PORT="${CADDY_PRIVATE_PORT:-8081}"

ADMIN_WRAPPER_HOST="${ADMIN_WRAPPER_HOST:-127.0.0.1}"
ADMIN_WRAPPER_PORT="${ADMIN_WRAPPER_PORT:-4002}"
ADMIN_WRAPPER_USER="${ADMIN_WRAPPER_USER:-homelab-admin}"
ADMIN_WRAPPER_USE_SUDO="${ADMIN_WRAPPER_USE_SUDO:-true}"
ADMIN_MAX_BODY_BYTES="${ADMIN_MAX_BODY_BYTES:-65536}"
ADMIN_SUBPROCESS_TIMEOUT="${ADMIN_SUBPROCESS_TIMEOUT:-30}"
ADMIN_AUDIT_LOG="${ADMIN_AUDIT_LOG:-${HOMELAB_ROOT}/data/admin-audit.log}"

DRY_RUN="${DRY_RUN:-false}"
export RAM_APP_BUDGET_MB DISK_WARN_PCT BACKUP_RETENTION SWAP_SIZE_MB
export JOURNALD_MAX DOCKER_LOG_MAX_SIZE DOCKER_LOG_MAX_FILE
export SERVER_HOST SERVER_USER SERVER_PORT KEEP_LAN_SSH_TEMP ADD_USER_TO_DOCKER_GROUP
export TS_FUNNEL_PORT TS_SERVE_PORT CADDY_PUBLIC_PORT CADDY_PRIVATE_PORT
export ADMIN_WRAPPER_HOST ADMIN_WRAPPER_PORT ADMIN_WRAPPER_USER ADMIN_WRAPPER_USE_SUDO
export ADMIN_MAX_BODY_BYTES ADMIN_SUBPROCESS_TIMEOUT ADMIN_AUDIT_LOG DRY_RUN

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
_hl_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }

log_info()  { printf '[%s] INFO  %s\n' "$(_hl_ts)" "$*" >&2; }
log_warn()  { printf '[%s] WARN  %s\n' "$(_hl_ts)" "$*" >&2; }
log_error() { printf '[%s] ERROR %s\n' "$(_hl_ts)" "$*" >&2; }
log_step()  { printf '\n[%s] === %s ===\n' "$(_hl_ts)" "$*" >&2; }

die() { log_error "$*"; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

require_root() {
  if [ "$(id -u)" -ne 0 ] && [ "${DRY_RUN}" != "true" ]; then
    die "This action must run as root (use sudo). Re-run with --dry-run to preview."
  fi
}

# ---------------------------------------------------------------------------
# Env loading
# ---------------------------------------------------------------------------
load_env_file() {
  local file="${1:-${HOMELAB_ENV_FILE}}"
  [ -f "$file" ] || return 0
  set -a
  # shellcheck disable=SC1090
  . "$file"
  set +a
}

# ---------------------------------------------------------------------------
# Dry-run aware execution
# ---------------------------------------------------------------------------
run() {
  if [ "${DRY_RUN}" = "true" ]; then
    printf '[dry-run] %s\n' "$*" >&2
    return 0
  fi
  "$@"
}

# run_quiet: like run, but only prints the command on dry-run.
run_quiet() {
  if [ "${DRY_RUN}" = "true" ]; then
    printf '[dry-run] %s\n' "$*" >&2
    return 0
  fi
  "$@"
}

# ---------------------------------------------------------------------------
# Backups
# ---------------------------------------------------------------------------
backup_file() {
  local src="$1"
  [ -e "$src" ] || return 0
  local ts dir dest
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  dir="${HOMELAB_ROOT}/backups/config-${ts}"
  dest="${dir}/${src#/}"
  if [ "${DRY_RUN}" = "true" ]; then
    printf '[dry-run] backup %s -> %s\n' "$src" "$dest" >&2
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  cp -a "$src" "$dest"
  log_info "backup: ${src} -> ${dest}"
}

# write_file <dest> (content on stdin) — backs up existing file first.
write_file() {
  local dest="$1"
  if [ "${DRY_RUN}" = "true" ]; then
    log_info "[dry-run] write ${dest}"
    cat >/dev/null
    return 0
  fi
  backup_file "$dest"
  mkdir -p "$(dirname "$dest")"
  cat > "$dest"
}

# ---------------------------------------------------------------------------
# JSON helpers (shell-only, deterministic)
# ---------------------------------------------------------------------------
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

# Convert human memory size (e.g. 256m, 1g, 512k) to whole MB (ceil-ish, min 1).
mem_to_mb() {
  local v="$1" num unit
  v="$(printf '%s' "$v" | tr '[:upper:]' '[:lower:]')"
  num="${v%[bkmg]}"
  unit="${v#"$num"}"
  case "$num" in
    ''|*[!0-9]*) printf '0'; return 0 ;;
  esac
  case "$unit" in
    ''|b)  printf '%s' "$(( (num + 1048575) / 1048576 ))" ;;
    k)     printf '%s' "$(( (num + 1023) / 1024 ))" ;;
    m)     printf '%s' "$num" ;;
    g)     printf '%s' "$(( num * 1024 ))" ;;
    *)     printf '0' ;;
  esac
}

# Emit a JSON array from newline-delimited JSON objects on stdin.
json_array_from_lines() {
  local first=1 line
  printf '['
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [ "$first" -eq 1 ]; then
      first=0
    else
      printf ','
    fi
    printf '%s' "$line"
  done
  printf ']'
}

# ---------------------------------------------------------------------------
# Audit log — append one JSON object per action.
# ---------------------------------------------------------------------------
audit_log() {
  local action="$1" target="${2:-}" message="${3:-}" ok="${4:-true}"
  local actor logf
  actor="${SUDO_USER:-${USER:-unknown}}"
  logf="${HOMELAB_ROOT}/data/admin-audit.log"
  if [ "${DRY_RUN}" = "true" ]; then
    return 0
  fi
  mkdir -p "$(dirname "$logf")" 2>/dev/null || true
  printf '{"ts":"%s","actor":"%s","action":"%s","target":"%s","ok":%s,"message":"%s"}\n' \
    "$(_hl_ts)" \
    "$(json_escape "$actor")" \
    "$(json_escape "$action")" \
    "$(json_escape "$target")" \
    "$ok" \
    "$(json_escape "$message")" >>"$logf" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Flag parsing helpers
# ---------------------------------------------------------------------------
# Removes --dry-run from "$@" and sets DRY_RUN; remaining args in ARGS array.
parse_dry_run_flag() {
  DRY_RUN="${DRY_RUN:-false}"
  ARGS=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) DRY_RUN=true ;;
      *) ARGS+=("$1") ;;
    esac
    shift
  done
  if [ "${#ARGS[@]}" -gt 0 ]; then
    set -- "${ARGS[@]}"
  else
    set --
  fi
}

# ---------------------------------------------------------------------------
# Simple validation helpers
# ---------------------------------------------------------------------------
is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

num_or_zero() {
  case "$1" in
    ''|*[!0-9]*) printf '0' ;;
    *) printf '%s' "$1" ;;
  esac
}

is_mem_size() {
  case "$1" in
    ''|*[!0-9bBkKmMgG]*) return 1 ;;
    *) return 0 ;;
  esac
}

is_cpu_value() {
  case "$1" in
    ''|.|*[!0-9.]*|*.*.*) return 1 ;;
    *) return 0 ;;
  esac
}

# Sum MEM_LIMIT (in MB) across apps/*/.env files.
apps_mem_total_mb() {
  local dir envf v mb total=0
  for dir in "${HOMELAB_ROOT}"/apps/*/; do
    [ -d "$dir" ] || continue
    envf="${dir}.env"
    [ -f "$envf" ] || continue
    v="$(sed -n 's/^MEM_LIMIT=//p' "$envf" 2>/dev/null | tail -n 1)"
    [ -n "$v" ] || continue
    v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
    mb="$(mem_to_mb "$v")"
    is_uint "$mb" || mb=0
    total=$(( total + mb ))
  done
  printf '%s' "$total"
}

# Read one KEY=value pair from an env file without sourcing it.
# Strips optional matching single/double quotes; prints nothing when absent.
read_env_value() {
  local file="$1" key="$2" line k v found=""
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ''|'#'*) continue ;;
      "${key}="*)
        v="${line#${key}=}"
        v="${v%$'\r'}"
        if [ "${#v}" -ge 2 ]; then
          case "$v" in
            \"*\") v="${v#\"}"; v="${v%\"}" ;;
            \'*\') v="${v#\'}"; v="${v%\'}" ;;
          esac
        fi
        found="$v"
        ;;
    esac
  done < "$file"
  printf '%s' "$found"
}

# Generate a cryptographically random lowercase hex secret without echoing it
# outside the caller's command substitution. Usage: gen_secret_hex [bytes]
gen_secret_hex() {
  local bytes="${1:-24}"
  is_uint "$bytes" || bytes=24
  [ "$bytes" -ge 16 ] || bytes=16
  python3 -c 'import secrets, sys; print(secrets.token_hex(int(sys.argv[1])))' "$bytes"
}
