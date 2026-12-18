#!/usr/bin/env bash
# scripts/tailscale-routes.sh — Map Tailscale Funnel (:443) & Serve (:8443).
#   Funnel 443  -> Caddy public  http://127.0.0.1:8080
#   Serve  8443 -> Caddy private http://127.0.0.1:8081
# Usage: tailscale-routes.sh apply|status|reset [--dry-run]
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
      echo "Usage: $0 apply|status|reset [--dry-run]"
      exit 0
      ;;
    *) ARGS+=("$1") ;;
  esac
  shift
done
if [ "${#ARGS[@]}" -gt 0 ]; then set -- "${ARGS[@]}"; else set --; fi

CMD="${1:-apply}"

ts_run() {
  if [ "$DRY_RUN" = "true" ]; then
    printf '[dry-run] tailscale %s\n' "$*" >&2
    return 0
  fi
  have tailscale || die "tailscale CLI not installed"
  tailscale "$@"
}

case "$CMD" in
  apply)
    is_uint "$TS_FUNNEL_PORT" || die "invalid TS_FUNNEL_PORT"
    is_uint "$TS_SERVE_PORT" || die "invalid TS_SERVE_PORT"
    is_uint "$CADDY_PRIVATE_PORT" || die "invalid CADDY_PRIVATE_PORT"
    is_uint "$CADDY_PUBLIC_PORT" || die "invalid CADDY_PUBLIC_PORT"
    log_info "Serving private Caddy on :${TS_SERVE_PORT} -> 127.0.0.1:${CADDY_PRIVATE_PORT}"
    ts_run serve --bg --https="${TS_SERVE_PORT}" "http://127.0.0.1:${CADDY_PRIVATE_PORT}"
    log_info "Funneling public Caddy on :${TS_FUNNEL_PORT} -> 127.0.0.1:${CADDY_PUBLIC_PORT}"
    ts_run funnel --bg --https="${TS_FUNNEL_PORT}" "http://127.0.0.1:${CADDY_PUBLIC_PORT}"
    audit_log "tailscale-routes-apply" "tailscale" "serve :${TS_SERVE_PORT} -> :${CADDY_PRIVATE_PORT}; funnel :${TS_FUNNEL_PORT} -> :${CADDY_PUBLIC_PORT}" true
    log_info "Tailscale routes applied"
    ;;
  status)
    if ! have tailscale; then
      log_warn "tailscale CLI not installed"
      exit 0
    fi
    log_info "tailscale serve status:"
    tailscale serve status 2>&1 || true
    log_info "tailscale funnel status:"
    tailscale funnel status 2>&1 || true
    ;;
  reset)
    ts_run serve reset
    if [ "$DRY_RUN" != "true" ]; then
      tailscale funnel reset 2>/dev/null || log_warn "tailscale funnel reset unavailable; remove in admin console"
    else
      printf '[dry-run] tailscale funnel reset\n' >&2
    fi
    audit_log "tailscale-routes-reset" "tailscale" "routes reset" true
    ;;
  *)
    die "unknown command: ${CMD} (use apply|status|reset)"
    ;;
esac
