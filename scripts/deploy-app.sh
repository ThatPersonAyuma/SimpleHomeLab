#!/usr/bin/env bash
# scripts/deploy-app.sh — Policy gate + deploy + auto-rollback Caddy snippet.
# Usage: deploy-app.sh check <app> [--tier public|private] [--dry-run]
#        deploy-app.sh deploy <app> [--tier public|private] [--dry-run]
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "${SCRIPT_DIR}/../lib/common.sh"
load_env_file

DRY_RUN="${DRY_RUN:-false}"
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    -h|--help)
      echo "Usage: $0 check|deploy <app> [--tier public|private] [--dry-run]"
      exit 0
      ;;
    *) ARGS+=("$1") ;;
  esac
  shift
done
if [ "${#ARGS[@]}" -gt 0 ]; then set -- "${ARGS[@]}"; else set --; fi

usage() {
  echo "Usage: $0 check|deploy <app> [--tier public|private] [--dry-run]"
}

CMD="${1:-}"
APP="${2:-}"
TIER_OVERRIDE=""
# Remaining args may contain --tier <value> after the app name.
if [ "${#ARGS[@]}" -ge 3 ]; then
  shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      --tier)
        shift
        TIER_OVERRIDE="${1:-}"
        [ -n "$TIER_OVERRIDE" ] || { log_error "missing value for --tier"; exit 2; }
        shift
        ;;
      *) log_error "unknown option: $1"; exit 2 ;;
    esac
  done
fi

if [ -z "$CMD" ] || [ -z "$APP" ]; then
  usage
  exit 2
fi

case "$APP" in
  ''|*[!a-z0-9_-]*) log_error "invalid app name: ${APP}"; exit 2 ;;
esac
case "$APP" in
  [a-z0-9]*) ;;
  *) log_error "invalid app name: ${APP}"; exit 2 ;;
esac

check_app() {
  local app="$1"
  local dir="${HOMELAB_ROOT}/apps/${app}"
  local compose="${dir}/docker-compose.yml"
  local errors=0

  if [ ! -d "$dir" ]; then
    log_error "app directory not found: apps/${app}"
    return 1
  fi
  if [ ! -f "$compose" ]; then
    log_error "missing docker-compose.yml in apps/${app}"
    return 1
  fi

  if grep -Eq '^[[:space:]]*privileged:[[:space:]]*true' "$compose"; then
    log_error "policy: privileged: true is forbidden (${app})"
    errors=$((errors + 1))
  fi
  if grep -q '/var/run/docker.sock' "$compose"; then
    log_error "policy: mounting /var/run/docker.sock is forbidden (${app})"
    errors=$((errors + 1))
  fi

  # Every port mapping must bind 127.0.0.1.
  local bad_ports
  bad_ports="$(awk '
    /^[[:space:]]*ports:[[:space:]]*$/ { inports=1; next }
    inports && /^[[:space:]]*[[:alnum:]_]+:/ { inports=0 }
    inports && /^[[:space:]]*-/ {
      if ($0 !~ /127\.0\.0\.1:/) print
    }
  ' "$compose")"
  if [ -n "$bad_ports" ]; then
    log_error "policy: every port must bind 127.0.0.1 (${app}):"
    printf '%s\n' "$bad_ports" >&2
    errors=$((errors + 1))
  fi
  if ! grep -q '127\.0\.0\.1:' "$compose"; then
    log_error "policy: no 127.0.0.1 port mapping found (${app})"
    errors=$((errors + 1))
  fi

  if ! grep -Eq '^[[:space:]]*mem_limit:' "$compose"; then
    log_error "policy: mem_limit is required (${app})"
    errors=$((errors + 1))
  fi
  if ! grep -Eq '^[[:space:]]*cpus:' "$compose"; then
    log_error "policy: cpus is required (${app})"
    errors=$((errors + 1))
  fi
  if ! grep -Eq '^[[:space:]]*restart:[[:space:]]*unless-stopped' "$compose"; then
    log_error "policy: restart: unless-stopped is required (${app})"
    errors=$((errors + 1))
  fi
  if ! grep -Eq '^[[:space:]]*healthcheck:' "$compose"; then
    log_error "policy: healthcheck is required (${app})"
    errors=$((errors + 1))
  fi

  if [ ! -f "${dir}/caddy-route.caddy" ] && [ ! -f "${dir}/caddy-route.caddy.tmpl" ]; then
    log_error "missing caddy-route.caddy (or .tmpl) in apps/${app}"
    errors=$((errors + 1))
  fi

  if [ -f "${dir}/.env" ]; then
    local db_mode
    db_mode="$(read_env_value "${dir}/.env" DB_MODE)"
    [ -n "$db_mode" ] || db_mode="sqlite"
    case "$db_mode" in
      sqlite|postgres) ;;
      *) log_error "policy: DB_MODE must be sqlite or postgres (${app}: ${db_mode})"
         errors=$((errors + 1)) ;;
    esac
  fi

  local total
  total="$(apps_mem_total_mb)"
  if [ "$total" -gt "$RAM_APP_BUDGET_MB" ]; then
    log_error "RAM budget exceeded: app limits total ${total}m > ${RAM_APP_BUDGET_MB}m"
    errors=$((errors + 1))
  fi

  if [ "$errors" -gt 0 ]; then
    return 1
  fi
  log_info "policy check passed for ${app} (app budget ${total}m / ${RAM_APP_BUDGET_MB}m)"
  return 0
}

render_route() {
  local app="$1" dir="$2" out="$3"
  if [ -f "${dir}/caddy-route.caddy" ]; then
    cp "${dir}/caddy-route.caddy" "$out"
    return 0
  fi
  local app_port=""
  if [ -f "${dir}/.env" ]; then
    app_port="$(sed -n 's/^APP_PORT=//p' "${dir}/.env" | tail -n 1)"
  fi
  [ -n "$app_port" ] || app_port="3000"
  sed -e "s|__APP__|${app}|g" -e "s|__PORT__|${app_port}|g" \
    "${dir}/caddy-route.caddy.tmpl" > "$out"
}

cmd_check() {
  if check_app "$APP"; then
    log_info "check: ${APP} OK"
    return 0
  fi
  die "check: ${APP} FAILED policy"
}

cmd_deploy() {
  local app="$1"
  local dir="${HOMELAB_ROOT}/apps/${app}"
  local tier="$TIER_OVERRIDE"

  if ! check_app "$app"; then
    die "deploy aborted: policy check failed for ${app}"
  fi

  # Ensure .env exists (from .env.example) so compose interpolation works.
  if [ ! -f "${dir}/.env" ]; then
    if [ -f "${dir}/.env.example" ]; then
      if [ "$DRY_RUN" = "true" ]; then
        log_info "[dry-run] create ${dir}/.env from .env.example"
      else
        cp "${dir}/.env.example" "${dir}/.env"
        chmod 600 "${dir}/.env"
      fi
    fi
  fi
  if [ -z "$tier" ] && [ -f "${dir}/.env" ]; then
    tier="$(sed -n 's/^TIER=//p' "${dir}/.env" | tail -n 1)"
  fi
  [ -n "$tier" ] || tier="public"
  case "$tier" in
    public|private) ;;
    *) die "invalid tier: ${tier} (use public or private)" ;;
  esac

  local db_mode="sqlite"
  if [ -f "${dir}/.env" ]; then
    db_mode="$(read_env_value "${dir}/.env" DB_MODE)"
    [ -n "$db_mode" ] || db_mode="sqlite"
  fi
  case "$db_mode" in
    sqlite|postgres) ;;
    *) die "invalid DB_MODE for ${app}: ${db_mode} (use sqlite or postgres)" ;;
  esac
  if [ "$db_mode" = "postgres" ]; then
    local db_admin="${HOMELAB_ROOT}/scripts/database-admin.sh"
    if [ "$DRY_RUN" = "true" ]; then
      log_info "[dry-run] database-admin.sh ensure ${app} (role/database app_${app}, credentials -> apps/${app}/.env)"
    else
      [ -f "$db_admin" ] || die "missing ${db_admin}; run setup step 08 first"
      if ! bash "$db_admin" ensure "$app"; then
        die "database provisioning failed for ${app}; deploy aborted"
      fi
    fi
  fi

  local route_dst="${HOMELAB_ROOT}/proxy/conf.d/${tier}/${app}.caddy"
  local route_tmp
  route_tmp="$(mktemp)"
  render_route "$app" "$dir" "$route_tmp"

  if [ "$DRY_RUN" = "true" ]; then
    log_info "[dry-run] install route ${route_dst} (tier=${tier})"
    log_info "[dry-run] docker compose -f ${dir}/docker-compose.yml --project-directory ${dir} up -d"
    log_info "[dry-run] caddy validate + systemctl restart caddy"
    rm -f "$route_tmp"
    return 0
  fi

  mkdir -p "$(dirname "$route_dst")"
  local prev="" had_prev=false
  if [ -f "$route_dst" ]; then
    prev="$(mktemp)"
    cp -a "$route_dst" "$prev"
    had_prev=true
  fi
  backup_file "$route_dst"
  cp "$route_tmp" "$route_dst"
  rm -f "$route_tmp"

  local rollback_route
  rollback_route() {
    if [ "$had_prev" = "true" ]; then
      cp -a "$prev" "$route_dst"
      rm -f "$prev"
    else
      rm -f "$route_dst"
    fi
  }

  # Compose up (build when a Dockerfile is present).
  local compose_cmd=(docker compose -f "${dir}/docker-compose.yml" --project-directory "${dir}" up -d)
  if [ -f "${dir}/Dockerfile" ]; then
    compose_cmd+=(--build)
  fi
  if ! have docker; then
    rollback_route
    die "docker not found; deploy aborted"
  fi
  if ! "${compose_cmd[@]}"; then
    rollback_route
    die "docker compose up failed; caddy route rolled back"
  fi

  # Validate Caddy config before restarting; rollback route on failure.
  if have caddy; then
    if ! caddy validate --config "${HOMELAB_ROOT}/proxy/Caddyfile" --adapter caddyfile; then
      rollback_route
      die "caddy validate failed; caddy route rolled back"
    fi
  else
    log_warn "caddy binary not found; skipping validate"
  fi
  if have systemctl; then
    # Caddy admin API is disabled (admin off), so reload via restart.
    if ! systemctl restart caddy; then
      rollback_route
      systemctl restart caddy 2>/dev/null || true
      die "caddy restart failed; caddy route rolled back"
    fi
  else
    log_warn "systemctl not found; skipping caddy restart"
  fi

  [ -n "$prev" ] && rm -f "$prev"
  audit_log "deploy" "$app" "deployed app ${app} tier=${tier} (caddy restarted)" true
  log_info "deployed ${app} (tier=${tier})"
}

case "$CMD" in
  check) cmd_check ;;
  deploy) cmd_deploy "$APP" ;;
  *) usage; exit 2 ;;
esac
