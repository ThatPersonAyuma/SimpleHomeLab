#!/usr/bin/env bash
# setup/09-verify-setup.sh — One-shot post-setup verification tests.
# Runs tests/verify_setup.py on the live host: static checks, systemd, loopback
# bindings, UFW, SSH hardening, Tailscale routes, HTTP/auth, app policy,
# E2E smoke-test deploy (public, left running), and container policy.
# Skip E2E with VERIFY_E2E=false (env or config/homelab.env) or --skip-e2e.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "${SCRIPT_DIR}/../lib/common.sh"
load_env_file

DRY_RUN="${DRY_RUN:-false}"
E2E="${VERIFY_E2E:-true}"
for a in "$@"; do
  case "$a" in
    --dry-run) DRY_RUN=true ;;
    --skip-e2e) E2E="false" ;;
    -h|--help)
      echo "Usage: $0 [--dry-run] [--skip-e2e]  (env VERIFY_E2E=false also skips E2E)"
      exit 0
      ;;
    *) die "unknown argument: $a" ;;
  esac
done
require_root

case "$E2E" in
  false|False|FALSE|0|no|NO|off|OFF) E2E="false" ;;
  *) E2E="true" ;;
esac

log_step "post-setup verification (one-shot tests)"

if [ "$DRY_RUN" = "true" ]; then
  log_info "[dry-run] run tests/verify_setup.py against the installed stack:"
  log_info "[dry-run]   static: validate-local + wrapper unit tests, Caddyfile validate, token mode 600, sudoers, unit, app policy, database compose (internal, no ports) and DB admin JSON"
  log_info "[dry-run]   runtime: systemd services/timers, loopback listeners :${CADDY_PUBLIC_PORT}/:${CADDY_PRIVATE_PORT}/:${ADMIN_WRAPPER_PORT}, UFW, sshd -T hardening, tailscale0 login, Serve/Funnel mappings, database container health/isolation"
  log_info "[dry-run]   http: public/private /health, /admin/ + assets, wrapper /health, API auth 401/200, sysinfo, RAM budget, /database/status"
  if [ "$E2E" = "true" ]; then
    log_info "[dry-run]   e2e: deploy smoke-test (public) + /smoke-test/health + X-Forwarded-Prefix/X-Forwarded-For; container runtime policy"
  else
    log_info "[dry-run]   e2e disabled (VERIFY_E2E=false); container runtime policy only"
  fi
  audit_log "setup-09" "host" "verification dry-run" true
  exit 0
fi

test_file="${HOMELAB_ROOT}/tests/verify_setup.py"
[ -f "$test_file" ] || die "missing ${test_file}"
export HOMELAB_ROOT
export VERIFY_E2E="$E2E"

if python3 "$test_file"; then
  log_info "post-setup verification passed"
  audit_log "setup-09-verify" "host" "verification tests passed" true
else
  rc=$?
  log_error "post-setup verification FAILED (exit ${rc}); fix the failed checks, then rerun: sudo ./setup.sh --step 09"
  audit_log "setup-09-verify" "host" "verification tests failed (exit ${rc})" false
  exit "$rc"
fi
