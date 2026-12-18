#!/usr/bin/env bash
# dev/validate-local.sh — Pre-push static validation on the dev device.
# Must run cleanly on Bash 3.2+ (macOS, Linux, WSL). No network access needed.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

failures=0
checks=0

pass() { checks=$((checks + 1)); }
fail() {
  checks=$((checks + 1))
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
}
section() { printf '\n== %s ==\n' "$*"; }

if ! command -v python3 >/dev/null 2>&1; then
  printf 'FAIL: python3 is required on the dev device\n' >&2
  exit 1
fi

# ---------------------------------------------------------------------------
section "Shell syntax (bash -n)"
for f in setup.sh lib/common.sh setup/*.sh scripts/*.sh dev/*.sh; do
  [ -f "$f" ] || continue
  if bash -n "$f"; then pass; else fail "bash -n: $f"; fi
done

if command -v shellcheck >/dev/null 2>&1; then
  section "shellcheck (-S error, -x)"
  for f in setup.sh lib/common.sh setup/*.sh scripts/*.sh dev/*.sh; do
    [ -f "$f" ] || continue
    if shellcheck -x -S error "$f"; then pass; else fail "shellcheck: $f"; fi
  done
else
  printf '  - shellcheck not installed; skipping\n'
fi

# ---------------------------------------------------------------------------
section "Python syntax (py_compile)"
for f in admin/wrapper/*.py admin/wrapper/tests/*.py apps/*/*.py tests/*.py; do
  [ -f "$f" ] || continue
  if python3 -m py_compile "$f"; then pass; else fail "py_compile: $f"; fi
done

# ---------------------------------------------------------------------------
section "JSON files"
for f in config/daemon.json; do
  [ -f "$f" ] || continue
  if python3 -m json.tool "$f" >/dev/null; then pass; else fail "invalid JSON: $f"; fi
done

# ---------------------------------------------------------------------------
section "YAML compose files"
for f in apps/*/docker-compose.yml apps/*/docker-compose.yml.tmpl database/*/docker-compose.yml; do
  [ -f "$f" ] || continue
  if python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1], encoding="utf-8"))' "$f" >/dev/null 2>&1; then
    pass
  elif python3 -c 'import yaml' >/dev/null 2>&1; then
    fail "invalid YAML: $f"
  else
    printf '  - PyYAML not installed; skipping YAML parse for %s\n' "$f"
  fi
done

# ---------------------------------------------------------------------------
section "Line endings (LF only)"
crlf_hits="$(
  find . \
    \( -name node_modules -o -name __pycache__ -o -name .git -o -name data -o -name backups \) -prune \
    -o -type f -print0 2>/dev/null \
    | xargs -0 grep -l $'\r' 2>/dev/null </dev/null || true
)"
if [ -n "$crlf_hits" ]; then
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    fail "CRLF line endings: $f"
  done <<EOF
$crlf_hits
EOF
else
  pass
fi

# ---------------------------------------------------------------------------
section "Wrapper security guardrails"
if grep -nE 'shell[[:space:]]*=[[:space:]]*True|os\.system|os\.popen|subprocess\.getoutput' \
  admin/wrapper/server.py admin/wrapper/ops.py; then
  fail "forbidden shell execution pattern in admin/wrapper runtime"
else
  pass
fi
if grep -nE '(^|[^0-9])0\.0\.0\.0' admin/wrapper/server.py admin/wrapper/ops.py \
  config/admin-wrapper.env.example config/systemd/homelab-admin-wrapper.service; then
  fail "0.0.0.0 reference in wrapper config/runtime (must stay 127.0.0.1)"
else
  pass
fi
if grep -nE '^[[:space:]]*privileged[[:space:]]*:[[:space:]]*true|/var/run/docker\.sock' \
  apps/app-template/docker-compose.yml.tmpl apps/smoke-test/docker-compose.yml database/postgres/docker-compose.yml; then
  fail "forbidden privileged/docker.sock in app/database compose files"
else
  pass
fi
database_compose="database/postgres/docker-compose.yml"
if [ ! -f "$database_compose" ]; then
  fail "missing ${database_compose}"
else
  if grep -nE '^[[:space:]]*ports[[:space:]]*:' "$database_compose"; then
    fail "shared PostgreSQL must not publish ports"
  else
    pass
  fi
  if grep -nE '^[[:space:]]*image[[:space:]]*:.*postgres:16-bookworm' "$database_compose" \
    && grep -nE '^[[:space:]]*internal[[:space:]]*:[[:space:]]*true' "$database_compose" \
    && grep -nE '^[[:space:]]*mem_limit[[:space:]]*:' "$database_compose" \
    && grep -nE '^[[:space:]]*healthcheck[[:space:]]*:' "$database_compose"; then
    pass
  else
    fail "database compose missing pinned image/internal network/limits/healthcheck policy"
  fi
fi
for f in proxy/conf.d/public/*.caddy; do
  [ -f "$f" ] || continue
  if grep -nE 'admin-api|/admin|4002|8081' "$f"; then
    fail "public Caddy route must not expose admin/private paths: $f"
  else
    pass
  fi
done

# ---------------------------------------------------------------------------
section "Frontend static checks"
for f in web/admin/index.html web/admin/style.css web/admin/app.js; do
  [ -f "$f" ] || { fail "missing frontend asset: $f"; continue; }
  if grep -nE 'https?://|//cdn\.|@import' "$f"; then
    fail "external URL/import found in $f (must be fully local)"
  else
    pass
  fi
done
if python3 - <<'PY'
import re
import sys

html = open("web/admin/index.html", encoding="utf-8").read()
js = open("web/admin/app.js", encoding="utf-8").read()
ids = set(re.findall(r'id="([^"]+)"', html))
used = set(re.findall(r"\$\('([^']+)'\)", js))
missing = sorted(used - ids)
if missing:
    print("app.js references missing DOM ids: " + ", ".join(missing), file=sys.stderr)
    sys.exit(1)
for asset in ("style.css", "app.js"):
    if asset not in html:
        print("index.html does not reference " + asset, file=sys.stderr)
        sys.exit(1)
PY
then
  pass
else
  fail "frontend HTML/JS DOM id or asset mismatch"
fi

# ---------------------------------------------------------------------------
section "Executable bits"
for f in setup.sh setup/*.sh scripts/*.sh \
  dev/validate-local.sh dev/push-to-server.sh dev/pull-backup.sh \
  apps/smoke-test/server.py tests/verify_setup.py; do
  [ -f "$f" ] || { fail "missing expected file: $f"; continue; }
  if [ -x "$f" ]; then pass; else fail "not executable: $f (run chmod +x)"; fi
done

# ---------------------------------------------------------------------------
section "JSON contract smoke tests (read-only, dry-run)"
if ./scripts/sysinfo.sh --json --dry-run | python3 -m json.tool >/dev/null 2>&1; then
  pass
else
  fail "sysinfo.sh --json --dry-run did not emit valid JSON"
fi
if ./scripts/docker-admin.sh status --json --dry-run | python3 -m json.tool >/dev/null 2>&1; then
  pass
else
  fail "docker-admin.sh status --json --dry-run did not emit valid JSON"
fi
if DRY_RUN=true ./scripts/database-admin.sh status --json | python3 -m json.tool >/dev/null 2>&1; then
  pass
else
  fail "database-admin.sh status --json did not emit valid JSON"
fi
if ./scripts/database-admin.sh ensure smoke-test --json --dry-run 2>/dev/null | python3 -m json.tool >/dev/null 2>&1; then
  pass
elif [ ! -f apps/smoke-test/.env ]; then
  printf '  - apps/smoke-test/.env absent (gitignored runtime file); checking invalid-mode fallback\n'
  if DRY_RUN=true ./scripts/docker-admin.sh create demo --image nginx:alpine --port 3010 --db-mode mysql --dry-run --json >/dev/null 2>&1; then
    fail "docker-admin.sh accepted invalid --db-mode"
  else
    pass
  fi
else
  fail "database-admin.sh ensure smoke-test --json --dry-run did not emit valid JSON"
fi

# ---------------------------------------------------------------------------
section "Wrapper unit tests"
if python3 -m unittest discover -s admin/wrapper/tests -p 'test_*.py' -q; then
  pass
else
  fail "admin/wrapper unit tests failed"
fi

# ---------------------------------------------------------------------------
printf '\n%s check(s), %s failure(s)\n' "$checks" "$failures"
if [ "$failures" -ne 0 ]; then
  printf 'validate-local: FAILED\n' >&2
  exit 1
fi
printf 'validate-local: OK\n'
