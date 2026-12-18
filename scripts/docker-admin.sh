#!/usr/bin/env bash
# scripts/docker-admin.sh — Safe Docker administration CLI.
# Contract: every command supports --json and emits one JSON object:
#   {"ok":true|false,"action":"...","target":"...","message":"...","data":{...}}
# Never deletes data volumes; refuses to remove images used by containers.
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
Usage: docker-admin.sh <command> [args] [--json] [--dry-run]

Commands:
  status
  images list | pull <image> | rm <image> | prune
  containers list | start <name> | stop <name> | restart <name> | rm <name>
  limits <name> <mem_limit> <cpus>
  create <app> --image <img> --port <p> [--container-port <cp>]
         [--mem <m>] [--cpus <c>] [--tier public|private]
         [--db-mode sqlite|postgres]

Notes:
  * Runtime limits are updated AND synced into apps/<name>/.env
    (MEM_LIMIT / CPU_LIMIT) so recreate keeps the new values.
  * --db-mode sqlite (default) uses local WAL under data/apps/<name>;
    --db-mode postgres provisions a dedicated app_<name> role/database on the
    shared homelab-postgres container during deploy-app.sh.
  * rm never passes -v; data volumes are preserved.
  * Image rm refuses images still referenced by any container.
EOF
}

# ---------------------------------------------------------------------------
# Output / audit helpers
# ---------------------------------------------------------------------------
json_result() {
  printf '{"ok":%s,"action":"%s","target":"%s","message":"%s","data":%s}\n' \
    "$1" "$(json_escape "$2")" "$(json_escape "$3")" "$(json_escape "$4")" "$5"
}

succeed() {
  local action="$1" target="$2" message="$3" data="${4:-}"
  [ -n "$data" ] || data='{}'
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

# ---------------------------------------------------------------------------
# Validators (allowlist — never trust caller input)
# ---------------------------------------------------------------------------
v_app() {
  local v="$1"
  [ -n "$v" ] || return 1
  [ "${#v}" -le 58 ] || return 1
  case "$v" in [a-z0-9]*) ;; *) return 1 ;; esac
  case "$v" in *[!a-z0-9_-]*) return 1 ;; esac
  return 0
}

v_db_mode() {
  case "$1" in sqlite|postgres) return 0 ;; *) return 1 ;; esac
}

v_image() {
  local v="$1"
  [ -n "$v" ] && [ "${#v}" -le 255 ] || return 1
  printf '%s' "$v" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._/:@-]*$'
}

v_mem() {
  local v="$1" mb
  printf '%s' "$v" | grep -Eq '^[0-9]{1,6}[bBkKmMgG]?$' || return 1
  mb="$(mem_to_mb "$v")"
  is_uint "$mb" && [ "$mb" -gt 0 ]
}

v_cpus() {
  local v="$1"
  printf '%s' "$v" | grep -Eq '^[0-9]{1,2}(\.[0-9]{1,2})?$' || return 1
  awk -v c="$v" 'BEGIN { exit !(c + 0 > 0 && c + 0 <= 16) }'
}

v_port() {
  local v="$1"
  is_uint "$v" || return 1
  [ "$v" -ge 1 ] && [ "$v" -le 65535 ]
}

v_tier() {
  case "$1" in public|private) return 0 ;; *) return 1 ;; esac
}

docker_usable() {
  have docker && docker info >/dev/null 2>&1
}

run_docker() {
  if [ "$DRY_RUN" = "true" ]; then
    printf '[dry-run] docker %s\n' "$*" >&2
    return 0
  fi
  have docker || return 127
  if [ "$JSON" = "true" ]; then
    # Keep stdout clean for the JSON envelope.
    docker "$@" 1>&2
  else
    docker "$@"
  fi
}

# Keep app .env in sync so docker compose recreate does not revert limits.
sync_app_limits() {
  local name="$1" mem="$2" cpus="$3" dir envf tmp found=0
  for dir in "${HOMELAB_ROOT}"/apps/*/; do
    [ -d "$dir" ] || continue
    if [ "$(basename "$dir")" = "$name" ] || grep -q "container_name:[[:space:]]*${name}[[:space:]]*$" "${dir}docker-compose.yml" 2>/dev/null; then
      envf="${dir}.env"
      if [ "$DRY_RUN" = "true" ]; then
        log_info "[dry-run] sync limits: ${envf} (MEM_LIMIT=${mem}, CPU_LIMIT=${cpus})"
        found=1
        continue
      fi
      if [ -f "$envf" ]; then
        backup_file "$envf"
      else
        : > "$envf"
      fi
      tmp="$(mktemp)"
      grep -v -E '^(MEM_LIMIT|CPU_LIMIT)=' "$envf" > "$tmp" 2>/dev/null || true
      printf 'MEM_LIMIT=%s\nCPU_LIMIT=%s\n' "$mem" "$cpus" >> "$tmp"
      cat "$tmp" > "$envf"
      rm -f "$tmp"
      chmod 600 "$envf" 2>/dev/null || true
      log_info "synced limits into ${envf}"
      found=1
    fi
  done
  [ "$found" -eq 1 ] || log_warn "no app dir/.env matched container '${name}'; runtime limits updated only"
}

render_template() {
  local src="$1" dest="$2"
  local app="$3" image="$4" port="$5" cport="$6" mem="$7" cpus="$8" tier="$9" dbmode="${10}"
  local dbname="app_${app}"
  sed \
    -e "s|__APP__|${app}|g" \
    -e "s|__IMAGE__|${image}|g" \
    -e "s|__CONTAINER_PORT__|${cport}|g" \
    -e "s|__PORT__|${port}|g" \
    -e "s|__MEM__|${mem}|g" \
    -e "s|__CPUS__|${cpus}|g" \
    -e "s|__TIER__|${tier}|g" \
    -e "s|__DB_MODE__|${dbmode}|g" \
    -e "s|__DB_NAME__|${dbname}|g" \
    "$src" > "$dest"
}

# ---------------------------------------------------------------------------
# status
# ---------------------------------------------------------------------------
cmd_status() {
  local budget mem_total=0 mem_used=0 mem_avail=0 mem_pct=0
  local disk_total_gb=0 disk_free_gb=0 disk_pct=0 disk_warn=false
  local ram_used=0 running=0 total=0 images=0 avail=false
  local df_total df_avail

  budget="$(num_or_zero "$RAM_APP_BUDGET_MB")"
  ram_used="$(apps_mem_total_mb)"

  if have free; then
    mem_total="$(free -m 2>/dev/null | awk '/^Mem:/{print $2; exit}' || true)"
    mem_used="$(free -m 2>/dev/null | awk '/^Mem:/{print $3; exit}' || true)"
    mem_avail="$(free -m 2>/dev/null | awk '/^Mem:/{print $7; exit}' || true)"
  fi
  mem_total="$(num_or_zero "$mem_total")"
  mem_used="$(num_or_zero "$mem_used")"
  mem_avail="$(num_or_zero "$mem_avail")"
  if [ "$mem_total" -gt 0 ]; then
    mem_pct=$(( mem_used * 100 / mem_total ))
  fi

  if have df; then
    df_total="$(df -Pm / 2>/dev/null | awk 'NR==2{print $2}' || true)"
    df_avail="$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}' || true)"
    disk_pct="$(df -Pm / 2>/dev/null | awk 'NR==2{gsub("%","",$5); print $5}' || true)"
    disk_total_gb=$(( $(num_or_zero "$df_total") / 1024 ))
    disk_free_gb=$(( $(num_or_zero "$df_avail") / 1024 ))
  fi
  disk_pct="$(num_or_zero "$disk_pct")"
  if [ "$disk_pct" -ge "$DISK_WARN_PCT" ]; then disk_warn=true; fi

  if docker_usable; then
    avail=true
    running="$(docker ps -q 2>/dev/null | wc -l | tr -d ' ' || true)"
    total="$(docker ps -aq 2>/dev/null | wc -l | tr -d ' ' || true)"
    images="$(docker images -q 2>/dev/null | sort -u | wc -l | tr -d ' ' || true)"
  fi
  running="$(num_or_zero "$running")"
  total="$(num_or_zero "$total")"
  images="$(num_or_zero "$images")"

  local data
  data="$(printf '{"docker_available":%s,"ram_budget_mb":%s,"ram_budget_used_mb":%s,"mem_total_mb":%s,"mem_used_mb":%s,"mem_available_mb":%s,"mem_used_pct":%s,"disk_total_gb":%s,"disk_free_gb":%s,"disk_used_pct":%s,"disk_warn_pct":%s,"disk_warn":%s,"containers_running":%s,"containers_total":%s,"images":%s}' \
    "$avail" "$budget" "$ram_used" "$mem_total" "$mem_used" "$mem_avail" "$mem_pct" \
    "$disk_total_gb" "$disk_free_gb" "$disk_pct" "$(num_or_zero "$DISK_WARN_PCT")" "$disk_warn" \
    "$running" "$total" "$images")"

  if [ "$JSON" = "true" ]; then
    succeed "status" "docker" "status collected" "$data"
  else
    printf 'Docker available     : %s\n' "$avail"
    printf 'App RAM budget       : %s/%s MB used by app limits\n' "$ram_used" "$budget"
    printf 'Host RAM             : %s/%s MB (%s%%)\n' "$mem_used" "$mem_total" "$mem_pct"
    printf 'Disk free            : %s GB free of %s GB (%s%% used, warn >= %s%%)\n' \
      "$disk_free_gb" "$disk_total_gb" "$disk_pct" "$DISK_WARN_PCT"
    [ "$disk_warn" = "true" ] && log_warn "disk usage >= ${DISK_WARN_PCT}% — run cleanup-disk.sh"
    printf 'Containers           : %s running / %s total\n' "$running" "$total"
    printf 'Images               : %s\n' "$images"
  fi
}

# ---------------------------------------------------------------------------
# images
# ---------------------------------------------------------------------------
cmd_images() {
  local sub="${1:-list}"
  case "$sub" in
    list)
      local data="[]"
      if docker_usable; then
        data="$(docker images --format '{{json .}}' 2>/dev/null | json_array_from_lines || true)"
      fi
      [ -n "$data" ] || data="[]"
      if [ "$JSON" = "true" ]; then
        json_result true "images-list" "images" "images listed" "$data"
      else
        if docker_usable; then
          docker images 2>/dev/null || true
        else
          printf 'docker not available\n'
        fi
      fi
      ;;
    pull)
      local img="${2:-}"
      v_image "$img" || fail "images-pull" "$img" "invalid image reference"
      if [ "$DRY_RUN" != "true" ]; then
        docker_usable || fail "images-pull" "$img" "docker daemon not available"
      fi
      run_docker pull "$img" || fail "images-pull" "$img" "docker pull failed for ${img}"
      succeed "images-pull" "$img" "pulled image ${img}"
      ;;
    rm)
      local img="${2:-}" used=""
      v_image "$img" || fail "images-rm" "$img" "invalid image reference"
      if [ "$DRY_RUN" != "true" ] && docker_usable; then
        used="$(docker ps -a --filter "ancestor=${img}" --format '{{.ID}}' 2>/dev/null | head -n 1 || true)"
        if [ -n "$used" ]; then
          fail "images-rm" "$img" "image is used by an existing container; remove the container first"
        fi
      fi
      run_docker rmi "$img" || fail "images-rm" "$img" "docker rmi failed for ${img}"
      succeed "images-rm" "$img" "removed image ${img} (volumes untouched)"
      ;;
    prune)
      if [ "$DRY_RUN" != "true" ]; then
        docker_usable || fail "images-prune" "dangling" "docker daemon not available"
      fi
      run_docker image prune -f || fail "images-prune" "dangling" "docker image prune failed"
      succeed "images-prune" "dangling" "pruned dangling images (volumes untouched)"
      ;;
    *)
      fail "images" "$sub" "unknown images subcommand: ${sub}"
      ;;
  esac
}

# ---------------------------------------------------------------------------
# containers
# ---------------------------------------------------------------------------
cmd_containers() {
  local sub="${1:-list}"
  case "$sub" in
    list)
      local data="[]"
      if docker_usable; then
        data="$(docker ps -a --format '{{json .}}' 2>/dev/null | json_array_from_lines || true)"
      fi
      [ -n "$data" ] || data="[]"
      if [ "$JSON" = "true" ]; then
        json_result true "containers-list" "containers" "containers listed" "$data"
      else
        if docker_usable; then
          docker ps -a 2>/dev/null || true
        else
          printf 'docker not available\n'
        fi
      fi
      ;;
    start|stop|restart)
      local name="${2:-}"
      v_app "$name" || fail "containers-${sub}" "$name" "invalid container name"
      if [ "$DRY_RUN" != "true" ]; then
        docker_usable || fail "containers-${sub}" "$name" "docker daemon not available"
      fi
      run_docker "$sub" "$name" || fail "containers-${sub}" "$name" "docker ${sub} failed for ${name}"
      succeed "containers-${sub}" "$name" "container ${name}: ${sub} ok"
      ;;
    rm)
      local name="${2:-}"
      v_app "$name" || fail "containers-rm" "$name" "invalid container name"
      if [ "$DRY_RUN" != "true" ]; then
        docker_usable || fail "containers-rm" "$name" "docker daemon not available"
      fi
      # No -v: never remove volumes.
      run_docker rm "$name" || fail "containers-rm" "$name" "docker rm failed for ${name}"
      succeed "containers-rm" "$name" "removed container ${name} (data volumes preserved)"
      ;;
    *)
      fail "containers" "$sub" "unknown containers subcommand: ${sub}"
      ;;
  esac
}

# ---------------------------------------------------------------------------
# limits
# ---------------------------------------------------------------------------
cmd_limits() {
  local name="${1:-}" mem="${2:-}" cpus="${3:-}"
  local req used=0 bytes mb cname cid

  v_app "$name" || fail "limits" "$name" "invalid container name"
  v_mem "$mem" || fail "limits" "$name" "invalid mem_limit (example: 256m, 512m, 1g)"
  v_cpus "$cpus" || fail "limits" "$name" "invalid cpus (0 < cpus <= 16, max 2 decimals)"

  req="$(mem_to_mb "$mem")"
  if [ "$req" -gt "$RAM_APP_BUDGET_MB" ]; then
    fail "limits" "$name" "requested ${req}m exceeds RAM budget ${RAM_APP_BUDGET_MB}m"
  fi

  if [ "$DRY_RUN" != "true" ] && docker_usable; then
    for cid in $(docker ps -q 2>/dev/null || true); do
      cname="$(docker inspect -f '{{.Name}}' "$cid" 2>/dev/null | sed 's#^/##' || true)"
      [ "$cname" = "$name" ] && continue
      bytes="$(docker inspect -f '{{.HostConfig.Memory}}' "$cid" 2>/dev/null || printf '0')"
      is_uint "$bytes" || bytes=0
      mb=$(( (bytes + 1048575) / 1048576 ))
      used=$(( used + mb ))
    done
  fi
  if [ $(( used + req )) -gt "$RAM_APP_BUDGET_MB" ]; then
    fail "limits" "$name" "requested ${req}m + others ${used}m exceeds RAM budget ${RAM_APP_BUDGET_MB}m"
  fi

  if [ "$DRY_RUN" != "true" ]; then
    docker_usable || fail "limits" "$name" "docker daemon not available"
  fi
  run_docker update --memory "$mem" --cpus "$cpus" "$name" || fail "limits" "$name" "docker update failed for ${name}"
  sync_app_limits "$name" "$mem" "$cpus"

  local data
  data="$(printf '{"name":"%s","mem_limit":"%s","cpus":"%s","ram_budget_mb":%s}' \
    "$(json_escape "$name")" "$(json_escape "$mem")" "$(json_escape "$cpus")" "$(num_or_zero "$RAM_APP_BUDGET_MB")")"
  succeed "limits" "$name" "limits updated for ${name}: mem_limit=${mem} cpus=${cpus}" "$data"
}

# ---------------------------------------------------------------------------
# create
# ---------------------------------------------------------------------------
cmd_create() {
  local app="${1:-}"
  if [ -z "$app" ]; then
    usage
    if [ "$DRY_RUN" = "true" ]; then exit 0; else exit 2; fi
  fi
  shift
  local image="" port="" cport="8000" mem="256m" cpus="0.50" tier="public" dbmode="sqlite"
  while [ $# -gt 0 ]; do
    case "$1" in
      --image) shift; image="${1:-}"; [ -n "$image" ] || fail "create" "$app" "missing value for --image"; shift ;;
      --port) shift; port="${1:-}"; [ -n "$port" ] || fail "create" "$app" "missing value for --port"; shift ;;
      --container-port) shift; cport="${1:-}"; [ -n "$cport" ] || fail "create" "$app" "missing value for --container-port"; shift ;;
      --mem|--mem-limit) shift; mem="${1:-}"; [ -n "$mem" ] || fail "create" "$app" "missing value for --mem"; shift ;;
      --cpus) shift; cpus="${1:-}"; [ -n "$cpus" ] || fail "create" "$app" "missing value for --cpus"; shift ;;
      --tier) shift; tier="${1:-}"; [ -n "$tier" ] || fail "create" "$app" "missing value for --tier"; shift ;;
      --db-mode) shift; dbmode="${1:-}"; [ -n "$dbmode" ] || fail "create" "$app" "missing value for --db-mode"; shift ;;
      *) fail "create" "$app" "unknown option: $1" ;;
    esac
  done

  v_app "$app" || fail "create" "$app" "invalid app name (use ^[a-z0-9][a-z0-9_-]*$, max 58 chars)"
  [ -n "$image" ] || fail "create" "$app" "--image is required"
  v_image "$image" || fail "create" "$app" "invalid image reference"
  v_port "$port" || fail "create" "$app" "--port must be an integer 1..65535"
  v_port "$cport" || fail "create" "$app" "--container-port must be an integer 1..65535"
  v_mem "$mem" || fail "create" "$app" "invalid --mem value (example: 256m)"
  v_cpus "$cpus" || fail "create" "$app" "invalid --cpus value (0 < cpus <= 16)"
  v_tier "$tier" || fail "create" "$app" "--tier must be public or private"
  v_db_mode "$dbmode" || fail "create" "$app" "--db-mode must be sqlite or postgres"

  local req total
  req="$(mem_to_mb "$mem")"
  total="$(apps_mem_total_mb)"
  if [ $(( total + req )) -gt "$RAM_APP_BUDGET_MB" ]; then
    fail "create" "$app" "RAM budget exceeded: existing ${total}m + new ${req}m > ${RAM_APP_BUDGET_MB}m"
  fi

  local tmpl="${HOMELAB_ROOT}/apps/app-template"
  local dir="${HOMELAB_ROOT}/apps/${app}"
  if [ -d "$dir" ]; then
    fail "create" "$app" "app directory already exists: apps/${app}"
  fi
  [ -d "$tmpl" ] || fail "create" "$app" "missing template directory: apps/app-template"

  local data
  data="$(printf '{"app":"%s","image":"%s","port":%s,"container_port":%s,"mem_limit":"%s","cpus":%s,"tier":"%s","db_mode":"%s"}' \
    "$(json_escape "$app")" "$(json_escape "$image")" "$port" "$cport" \
    "$(json_escape "$mem")" "$(json_escape "$cpus")" "$(json_escape "$tier")" "$dbmode")"

  if [ "$DRY_RUN" = "true" ]; then
    succeed "create" "$app" "would scaffold apps/${app} (image=${image} port=127.0.0.1:${port}->${cport} mem=${mem} cpus=${cpus} tier=${tier} db_mode=${dbmode})" "$data"
    return 0
  fi

  mkdir -p "$dir" "${HOMELAB_ROOT}/data/apps/${app}"
  render_template "${tmpl}/docker-compose.yml.tmpl" "${dir}/docker-compose.yml" \
    "$app" "$image" "$port" "$cport" "$mem" "$cpus" "$tier" "$dbmode"
  render_template "${tmpl}/.env.tmpl" "${dir}/.env" \
    "$app" "$image" "$port" "$cport" "$mem" "$cpus" "$tier" "$dbmode"
  render_template "${tmpl}/caddy-route.caddy.tmpl" "${dir}/caddy-route.caddy" \
    "$app" "$image" "$port" "$cport" "$mem" "$cpus" "$tier" "$dbmode"
  chmod 600 "${dir}/.env" 2>/dev/null || true
  if [ -f "${tmpl}/db.py" ]; then
    cp "${tmpl}/db.py" "${dir}/db.py"
    chmod 0644 "${dir}/db.py" 2>/dev/null || true
  fi

  if [ "$dbmode" = "postgres" ]; then
    succeed "create" "$app" "created apps/${app} (db_mode=postgres); credentials are provisioned on deploy-app.sh deploy ${app} --tier ${tier}" "$data"
  else
    succeed "create" "$app" "created apps/${app} (db_mode=sqlite WAL); next: deploy-app.sh deploy ${app} --tier ${tier}" "$data"
  fi
}

# ---------------------------------------------------------------------------
# audit
# ---------------------------------------------------------------------------
cmd_audit() {
  local n="${1:-50}" logf="${HOMELAB_ROOT}/data/admin-audit.log" data="[]"
  if ! is_uint "$n"; then n=50; fi
  if [ "$n" -gt 500 ]; then n=500; fi
  if [ -f "$logf" ]; then
    if [ "$JSON" = "true" ]; then
      data="$(tail -n "$n" "$logf" 2>/dev/null | grep -E '^\{' | json_array_from_lines || true)"
      [ -n "$data" ] || data="[]"
    else
      tail -n "$n" "$logf" 2>/dev/null || true
    fi
  fi
  if [ "$JSON" = "true" ]; then
    json_result true "audit" "admin-audit.log" "audit log tail" "$data"
  fi
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
CMD="${1:-}"
if [ "$CMD" = "--help" ] || [ -z "$CMD" ]; then
  usage
  exit 0
fi
shift || true

case "$CMD" in
  status) cmd_status ;;
  images) cmd_images "${1:-list}" "${2:-}" ;;
  containers) cmd_containers "${1:-list}" "${2:-}" ;;
  limits) cmd_limits "${1:-}" "${2:-}" "${3:-}" ;;
  create) cmd_create "$@" ;;
  audit) cmd_audit "${1:-50}" ;;
  *) fail "$CMD" "" "unknown command: ${CMD}" ;;
esac
