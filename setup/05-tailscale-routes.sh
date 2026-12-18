#!/usr/bin/env bash
# setup/05-tailscale-routes.sh — Apply Tailscale Funnel (:443) & Serve (:8443).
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

log_step "Tailscale routes"
script="${HOMELAB_ROOT}/scripts/tailscale-routes.sh"
[ -f "$script" ] || die "missing ${script}"

if [ "$DRY_RUN" = "true" ]; then
  DRY_RUN=true bash "$script" apply --dry-run
else
  DRY_RUN=false bash "$script" apply
fi
log_info "Tailscale routes step complete"
