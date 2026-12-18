#!/usr/bin/env bash
# dev/push-to-server.sh — Sync this repo to the server over SSH/tailnet.
# Safe: never pushes local secrets or runtime data; never deletes remote files.
# Requires config/homelab.env (SERVER_HOST, SERVER_USER) or env overrides.
# Usage:
#   ./dev/push-to-server.sh --dry-run
#   ./dev/push-to-server.sh
#   ./dev/push-to-server.sh --run [--setup-args "--step 00"]
# Bash 3.2+ compatible.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/common.sh
. "${ROOT}/lib/common.sh"
load_env_file

DRY_RUN="false"
RUN_SETUP="false"
SETUP_ARGS=""
SKIP_VALIDATE="false"

usage() {
  cat <<'EOF'
Usage: push-to-server.sh [--dry-run] [--run] [--setup-args "<args>"] [--skip-validate]

  --dry-run            Print the validation, rsync, and ssh commands only.
  --run                After syncing, run "sudo /opt/homelab/setup.sh" on the server.
  --setup-args "<a>"   Arguments for setup.sh (implies --run), e.g. "--step 00".
  --skip-validate      Skip ./dev/validate-local.sh before syncing.
  -h, --help           Show this help.

Environment / config/homelab.env:
  SERVER_HOST, SERVER_USER, SERVER_PORT (default 22)
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN="true" ;;
    --run) RUN_SETUP="true" ;;
    --setup-args)
      shift
      [ $# -gt 0 ] || die "--setup-args requires a value"
      SETUP_ARGS="$1"
      RUN_SETUP="true"
      ;;
    --setup-args=*)
      SETUP_ARGS="${1#--setup-args=}"
      RUN_SETUP="true"
      ;;
    --skip-validate) SKIP_VALIDATE="true" ;;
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

if [ "$SKIP_VALIDATE" != "true" ]; then
  log_info "running local validation"
  if [ "$DRY_RUN" = "true" ]; then
    printf '[dry-run] %s/dev/validate-local.sh\n' "$ROOT" >&2
  else
    "${ROOT}/dev/validate-local.sh"
  fi
fi

# Secrets and runtime state are NEVER pushed. No --delete: server-generated
# routes, data/, backups/, and kernel artifacts must stay untouched.
RSYNC_ARGS=(
  -az
  --human-readable
  --itemize-changes
  -e "ssh ${SSH_OPTS}"
  --exclude "data/"
  --exclude "backups/"
  --exclude "config/homelab.env"
  --exclude "config/admin-wrapper.env"
  --exclude "config/database/postgres.env"
  --exclude "apps/*/.env"
  --exclude ".opencode/node_modules/"
  --exclude ".git/"
  --exclude "__pycache__/"
  --exclude "*.pyc"
  --exclude ".DS_Store"
)
RSYNC_CMD=(rsync "${RSYNC_ARGS[@]}" "${ROOT}/" "${REMOTE}:/opt/homelab/")

log_info "sync -> ${REMOTE}:/opt/homelab/"
if [ "$DRY_RUN" = "true" ]; then
  printf '[dry-run] ' >&2
  printf '%q ' "${RSYNC_CMD[@]}" >&2
  printf '\n' >&2
else
  "${RSYNC_CMD[@]}"
  log_info "sync complete"
fi

if [ "$RUN_SETUP" = "true" ]; then
  REMOTE_CMD="sudo /opt/homelab/setup.sh"
  if [ -n "$SETUP_ARGS" ]; then
    REMOTE_CMD="${REMOTE_CMD} ${SETUP_ARGS}"
  fi
  if [ "$DRY_RUN" = "true" ]; then
    printf '[dry-run] ssh %s %s %q\n' "$SSH_OPTS" "$REMOTE" "$REMOTE_CMD" >&2
  else
    log_info "running remote setup: ${REMOTE_CMD}"
    # -t allocates a TTY so sudo can prompt if NOPASSWD is not configured.
    # shellcheck disable=SC2086
    ssh -t ${SSH_OPTS} "$REMOTE" "$REMOTE_CMD"
  fi
fi

log_info "push-to-server finished"
