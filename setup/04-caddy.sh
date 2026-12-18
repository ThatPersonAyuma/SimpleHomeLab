#!/usr/bin/env bash
# setup/04-caddy.sh — Install Caddy host daemon and render proxy/Caddyfile.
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

log_step "Caddy host"

if ! have caddy; then
  if [ "$DRY_RUN" = "true" ]; then
    log_info "[dry-run] apt-get install -y caddy"
  else
    apt-get update -y
    apt-get install -y caddy
  fi
else
  log_info "caddy already installed"
fi

tmpl="${HOMELAB_ROOT}/config/Caddyfile.tmpl"
out="${HOMELAB_ROOT}/proxy/Caddyfile"
[ -f "$tmpl" ] || die "missing ${tmpl}"

render_caddyfile() {
  sed \
    -e "s|__CADDY_PUBLIC_PORT__|${CADDY_PUBLIC_PORT}|g" \
    -e "s|__CADDY_PRIVATE_PORT__|${CADDY_PRIVATE_PORT}|g" \
    -e "s|__HOMELAB_ROOT__|${HOMELAB_ROOT}|g" \
    "$tmpl"
}

tmp="$(mktemp)"
render_caddyfile > "$tmp"
changed=false
if [ -f "$out" ] && cmp -s "$tmp" "$out"; then
  log_info "proxy/Caddyfile already up to date"
else
  changed=true
  if [ "$DRY_RUN" = "true" ]; then
    log_info "[dry-run] write ${out} (public :${CADDY_PUBLIC_PORT}, private :${CADDY_PRIVATE_PORT})"
  else
    backup_file "$out"
    install -m 0644 "$tmp" "$out"
  fi
fi
rm -f "$tmp"

# Ensure drop-in directories exist.
run mkdir -p "${HOMELAB_ROOT}/proxy/conf.d/public" "${HOMELAB_ROOT}/proxy/conf.d/private"

# systemd override: run Caddy against /opt/homelab/proxy/Caddyfile.
caddy_bin="$(command -v caddy 2>/dev/null || printf '/usr/bin/caddy')"
override="/etc/systemd/system/caddy.service.d/override.conf"
override_tmp="$(mktemp)"
cat > "$override_tmp" <<EOF
[Service]
ExecStart=
ExecStart=${caddy_bin} run --environ --config ${out} --adapter caddyfile
# Caddyfile sets "admin off", so reload is not available; restart to apply.
ExecReload=
EOF
override_changed=false
if [ -f "$override" ] && cmp -s "$override_tmp" "$override"; then
  log_info "caddy systemd override already up to date"
else
  override_changed=true
  if [ "$DRY_RUN" = "true" ]; then
    log_info "[dry-run] write ${override}"
  else
    mkdir -p "$(dirname "$override")"
    backup_file "$override"
    install -m 0644 "$override_tmp" "$override"
  fi
fi
rm -f "$override_tmp"

if [ "$DRY_RUN" = "true" ]; then
  log_info "[dry-run] systemctl daemon-reload"
  log_info "[dry-run] ${caddy_bin} validate --config ${out} --adapter caddyfile"
  log_info "[dry-run] systemctl enable --now caddy"
else
  systemctl daemon-reload
  if have caddy; then
    if ! caddy validate --config "$out" --adapter caddyfile; then
      die "caddy validate failed for ${out}"
    fi
  fi
  systemctl enable caddy
  if [ "$changed" = "true" ] || [ "$override_changed" = "true" ]; then
    systemctl restart caddy
  else
    systemctl start caddy
  fi
  log_info "caddy running with ${out}"
fi

log_info "Caddy step complete"
audit_log "setup-04" "host" "caddy configured (public :${CADDY_PUBLIC_PORT}, private :${CADDY_PRIVATE_PORT})" true
