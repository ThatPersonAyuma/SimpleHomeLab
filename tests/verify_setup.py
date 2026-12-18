#!/usr/bin/env python3
"""Post-setup verification test suite (run once at the end of setup).

Invoked by setup/09-verify-setup.sh on the real server. Exercises static
contracts, systemd services, loopback bindings, UFW, SSH hardening, Tailscale
routes, shared PostgreSQL, HTTP endpoints/auth, app policy, an E2E smoke-test
deploy (public tier, left running), and runtime container policy. Stdlib only, no shell=True, never
prints the admin token. Exits non-zero if any check fails.
"""

import json
import os
import re
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.request

ROOT = os.environ.get("HOMELAB_ROOT", "/opt/homelab")
PUBLIC_PORT = int(os.environ.get("CADDY_PUBLIC_PORT", "8080"))
PRIVATE_PORT = int(os.environ.get("CADDY_PRIVATE_PORT", "8081"))
WRAPPER_PORT = int(os.environ.get("ADMIN_WRAPPER_PORT", "4002"))
TS_FUNNEL_PORT = int(os.environ.get("TS_FUNNEL_PORT", "443"))
TS_SERVE_PORT = int(os.environ.get("TS_SERVE_PORT", "8443"))
ENV_FILE = os.path.join(ROOT, "config", "admin-wrapper.env")
KEEP_LAN_SSH_TEMP = os.environ.get("KEEP_LAN_SSH_TEMP", "true").lower() == "true"
E2E = os.environ.get("VERIFY_E2E", "true").strip().lower() not in ("0", "false", "no", "off")

PASSED = []
FAILED = []
SKIPPED = []
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def section(title):
    print("\n== %s ==" % title, flush=True)


def passed(desc):
    PASSED.append(desc)
    print("  [PASS] " + desc, flush=True)


def failed(desc):
    FAILED.append(desc)
    print("  [FAIL] " + desc, flush=True)


def skipped(desc):
    SKIPPED.append(desc)
    print("  [SKIP] " + desc, flush=True)


def check(desc, cond, detail=""):
    if cond:
        passed(desc)
    elif detail:
        failed("%s (%s)" % (desc, detail))
    else:
        failed(desc)


def show_tail(text, limit=15):
    for line in str(text or "").strip().splitlines()[-limit:]:
        print("        " + line, flush=True)


def run_cmd(argv, timeout=30):
    env = dict(os.environ)
    env["LC_ALL"] = "C"
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, check=False, env=env)
        return p.returncode, p.stdout or "", p.stderr or ""
    except FileNotFoundError:
        return 127, "", "command not found"
    except subprocess.TimeoutExpired:
        return 124, "", "command timed out"
    except OSError as exc:
        return 126, "", type(exc).__name__


def http_get(url, token=None, timeout=8):
    headers = {"Accept": "application/json, text/html;q=0.9, */*;q=0.5", "User-Agent": "homelab-verify/1.0"}
    if token is not None:
        headers["Authorization"] = "Bearer " + token
    req = urllib.request.Request(url, headers=headers, method="GET")
    try:
        with OPENER.open(req, timeout=timeout) as resp:
            return resp.getcode(), resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as exc:
        try:
            body = exc.read().decode("utf-8", "replace")
        except Exception:
            body = ""
        return exc.code, body
    except Exception as exc:
        return 0, type(exc).__name__


def load_token(path):
    token = ""
    try:
        with open(path, "r", encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, val = line.split("=", 1)
                if key.strip() == "ADMIN_WRAPPER_TOKEN":
                    val = val.strip()
                    if len(val) >= 2 and val[0] == val[-1] and val[0] in "\"'":
                        val = val[1:-1]
                    token = val
    except OSError:
        return ""
    return token


# -- static validation & policy --------------------------------------------
def static_checks():
    section("Static validation & policy")
    rc, out, err = run_cmd(["bash", os.path.join(ROOT, "dev", "validate-local.sh")], timeout=120)
    if rc == 0:
        passed("static validation + wrapper unit tests (dev/validate-local.sh)")
    else:
        failed("static validation + wrapper unit tests (dev/validate-local.sh)")
        show_tail(out + "\n" + err)

    try:
        mode = stat.S_IMODE(os.stat(ENV_FILE).st_mode)
    except OSError:
        mode = None
    check("wrapper env file exists with mode 600", mode == 0o600, "mode=%s" % (oct(mode) if mode is not None else "missing"))
    token = load_token(ENV_FILE)
    check("wrapper bearer token configured (>=32 chars)", len(token) >= 32)

    rc, out, err = run_cmd(["caddy", "validate", "--config", os.path.join(ROOT, "proxy", "Caddyfile"), "--adapter", "caddyfile"], timeout=20)
    check("Caddyfile validates (caddy validate)", rc == 0, (err or out).strip()[-160:])

    rc, _, _ = run_cmd(["visudo", "-cf", "/etc/sudoers.d/homelab-admin-wrapper"], timeout=15)
    try:
        sudoers = open("/etc/sudoers.d/homelab-admin-wrapper", "r", encoding="utf-8").read()
    except OSError:
        sudoers = ""
    rules_ok = all((os.path.join(ROOT, "scripts", name)) in sudoers for name in ("docker-admin.sh", "sysinfo.sh", "deploy-app.sh", "database-admin.sh"))
    check("sudoers rule validates and references the 4 allowlisted scripts", rc == 0 and rules_ok)

    db_compose = os.path.join(ROOT, "database", "postgres", "docker-compose.yml")
    try:
        db_compose_text = open(db_compose, "r", encoding="utf-8").read()
    except OSError:
        db_compose_text = ""
    check("shared PostgreSQL compose exists with pinned image and no published ports",
          bool(db_compose_text)
          and "postgres:16-bookworm" in db_compose_text
          and re.search(r"^\s*ports\s*:", db_compose_text, re.M) is None
          and re.search(r"^\s*internal\s*:\s*true", db_compose_text, re.M) is not None)
    check("template DB helper exists (SQLite WAL + PostgreSQL connection)",
          os.path.isfile(os.path.join(ROOT, "apps", "app-template", "db.py")))

    unit_dst = "/etc/systemd/system/homelab-admin-wrapper.service"
    try:
        unit_same = open(unit_dst, "r", encoding="utf-8").read() == open(os.path.join(ROOT, "config", "systemd", "homelab-admin-wrapper.service"), "r", encoding="utf-8").read()
    except OSError:
        unit_same = False
    check("wrapper systemd unit installed matches repository config", unit_same)

    apps_dir = os.path.join(ROOT, "apps")
    for name in sorted(os.listdir(apps_dir)) if os.path.isdir(apps_dir) else []:
        if name == "app-template" or not os.path.isdir(os.path.join(apps_dir, name)):
            continue
        rc, out, err = run_cmd(["bash", os.path.join(ROOT, "scripts", "deploy-app.sh"), "check", name], timeout=30)
        check("app policy check: " + name, rc == 0, (err or out).strip()[-160:])


# -- systemd services --------------------------------------------------------
def service_checks():
    section("Systemd services")
    for label, names in (("caddy", ("caddy",)), ("docker", ("docker",)), ("tailscaled", ("tailscaled",)),
                         ("homelab-admin-wrapper", ("homelab-admin-wrapper",)), ("OpenSSH", ("ssh", "sshd"))):
        active = False
        for name in names:
            rc, _, _ = run_cmd(["systemctl", "is-active", "--quiet", name], timeout=10)
            if rc == 0:
                active = True
                break
        check("service active: " + label, active)
    # Caddy admin API must stay disabled (loopback-only binding check cannot
    # catch a public admin listener, so verify both port 2019 listeners).
    rc, out, _ = run_cmd(["ss", "-ltn"], timeout=10)
    admin_public = re.search(r"(?:0\.0\.0\.0|\*|\[::\]):2019(?:\s|$)", out) if rc == 0 else None
    check("Caddy admin API not listening on a wildcard address", admin_public is None)
    for timer in ("homelab-cleanup.timer", "homelab-backup.timer"):
        rc, _, _ = run_cmd(["systemctl", "is-enabled", "--quiet", timer], timeout=10)
        check("timer enabled: " + timer, rc == 0)


# -- loopback ports ----------------------------------------------------------
def port_checks():
    section("Loopback port bindings")
    rc, out, err = run_cmd(["ss", "-ltn"], timeout=10)
    if rc != 0:
        failed("ss -ltn failed; cannot verify listeners")
        return
    lines = out.splitlines()
    for port, label in ((PUBLIC_PORT, "Caddy public"), (PRIVATE_PORT, "Caddy private"), (WRAPPER_PORT, "admin wrapper")):
        has_loop = any(re.search(r"127\.0\.0\.1:%d(?:\s|$)" % port, line) for line in lines)
        check("%s listens on 127.0.0.1:%d" % (label, port), has_loop)
        wildcard = any(re.search(r"(?:^|\s)(?:0\.0\.0\.0|\*|\[::\]):%d(?:\s|$)" % port, line) for line in lines)
        check("%s is not bound to wildcard on :%d" % (label, port), not wildcard)


# -- UFW --------------------------------------------------------------------
def ufw_checks():
    section("UFW firewall")
    rc, out, err = run_cmd(["ufw", "status", "verbose"], timeout=15)
    if rc != 0:
        failed("ufw status verbose failed")
        return
    lines = out.splitlines()
    check("ufw active", any(line.strip() == "Status: active" for line in lines))
    check("ufw default deny incoming", re.search(r"^Default: deny \(incoming\)", out, re.M) is not None)
    allow_lines = [line.strip() for line in lines if "ALLOW IN" in line]
    ssh_ts = [line for line in allow_lines if re.match(r"^22(?:/tcp)?[^A-Z]*on tailscale0[^A-Z]*ALLOW IN\b", line)]
    ssh_lan = [line for line in allow_lines if re.match(r"^22(?:/tcp)?(?:\s+\(v6\))?\s+ALLOW IN\b", line)]
    unexpected = [line for line in allow_lines if line not in ssh_ts and line not in ssh_lan]
    check("ufw allows SSH 22 on tailscale0", bool(ssh_ts))
    check("ufw has no other allow rules (8080/8081/4002/app stay closed)", not unexpected,
          "; ".join(unexpected))
    if KEEP_LAN_SSH_TEMP:
        skipped("LAN-wide SSH 22 rule check (KEEP_LAN_SSH_TEMP=true intentionally set)")
    else:
        check("ufw has no LAN-wide SSH 22 rule (KEEP_LAN_SSH_TEMP=false)", not ssh_lan,
              "; ".join(ssh_lan))


# -- SSH hardening & Tailscale ----------------------------------------------
def ssh_tailscale_checks():
    section("SSH hardening & Tailscale")
    sshd = None
    for candidate in ("/usr/sbin/sshd", "/usr/bin/sshd"):
        if os.path.isfile(candidate):
            sshd = candidate
            break
    if sshd:
        rc, out, err = run_cmd([sshd, "-T"], timeout=15)
        opts = {}
        for line in out.splitlines():
            parts = line.split(None, 1)
            if len(parts) == 2:
                opts[parts[0].lower()] = parts[1].strip().lower()
        check("sshd effective: PasswordAuthentication no", rc == 0 and opts.get("passwordauthentication") == "no")
        check("sshd effective: PermitRootLogin no", rc == 0 and opts.get("permitrootlogin") == "no")
        check("sshd effective: PubkeyAuthentication yes", rc == 0 and opts.get("pubkeyauthentication") == "yes")
    else:
        failed("sshd binary not found; cannot verify SSH hardening")

    keys_ok = False
    candidates = ["/root/.ssh/authorized_keys"]
    home = "/home"
    if os.path.isdir(home):
        for name in os.listdir(home):
            candidates.append(os.path.join(home, name, ".ssh", "authorized_keys"))
    for path in candidates:
        try:
            if os.path.getsize(path) > 0:
                keys_ok = True
                break
        except OSError:
            continue
    check("SSH authorized_keys present", keys_ok)

    rc, out, err = run_cmd(["tailscale", "ip", "-4"], timeout=15)
    check("Tailscale logged in (IPv4 present)", rc == 0 and any(line.strip().startswith("100.") for line in out.splitlines()))
    rc, out, err = run_cmd(["ip", "-4", "addr", "show", "dev", "tailscale0"], timeout=10)
    check("tailscale0 interface has IPv4 address", rc == 0 and "inet " in out)

    section("Tailscale route mappings")
    serve_target = "127.0.0.1:%d" % PRIVATE_PORT
    rc, out, err = run_cmd(["tailscale", "serve", "status"], timeout=15)
    check("Tailscale Serve :%d -> %s" % (TS_SERVE_PORT, serve_target), rc == 0 and serve_target in (out + err))
    funnel_target = "127.0.0.1:%d" % PUBLIC_PORT
    rc, out, err = run_cmd(["tailscale", "funnel", "status"], timeout=15)
    check("Tailscale Funnel :%d -> %s" % (TS_FUNNEL_PORT, funnel_target), rc == 0 and funnel_target in (out + err))


# -- end-to-end smoke test ---------------------------------------------------
def e2e_smoke_test():
    section("End-to-end smoke test (public tier)")
    if not E2E:
        skipped("E2E smoke-test disabled (VERIFY_E2E=false)")
        return
    smoke_dir = os.path.join(ROOT, "apps", "smoke-test")
    if not os.path.isdir(smoke_dir):
        failed("apps/smoke-test directory missing")
        return
    smoke_port = 3001
    env_path = os.path.join(smoke_dir, ".env")
    if os.path.isfile(env_path):
        try:
            with open(env_path, "r", encoding="utf-8") as fh:
                for line in fh:
                    if line.startswith("APP_PORT="):
                        smoke_port = int(line.split("=", 1)[1].strip())
        except (OSError, ValueError):
            smoke_port = 3001

    print("  [INFO] deploying smoke-test (public, 64m) — left running after test", flush=True)
    rc, out, err = run_cmd(["bash", os.path.join(ROOT, "scripts", "deploy-app.sh"), "deploy", "smoke-test", "--tier", "public"], timeout=600)
    if rc != 0:
        failed("deploy smoke-test via deploy-app.sh")
        show_tail(out + "\n" + err)
        return
    passed("smoke-test deployed (policy + docker compose up + Caddy restart)")

    deadline = time.time() + 90
    loop_ok = False
    while time.time() < deadline:
        code, body = http_get("http://127.0.0.1:%d/health" % smoke_port)
        if code == 200:
            try:
                if json.loads(body).get("status") == "ok":
                    loop_ok = True
                    break
            except Exception:
                pass
        time.sleep(2)
    check("smoke-test healthy on loopback 127.0.0.1:%d/health (waited <=90s)" % smoke_port, loop_ok)
    if not loop_ok:
        skipped("smoke-test checks via Caddy public listener")
        return

    code, body = http_get("http://127.0.0.1:%d/smoke-test/health" % PUBLIC_PORT)
    health_ok = False
    if code == 200:
        try:
            health_ok = json.loads(body).get("status") == "ok"
        except Exception:
            health_ok = False
    check("smoke-test /smoke-test/health via Caddy public listener", health_ok, "got HTTP %s" % code)

    code, body = http_get("http://127.0.0.1:%d/smoke-test/" % PUBLIC_PORT)
    header_ok = False
    detail = "got HTTP %s" % code
    if code == 200:
        try:
            obj = json.loads(body)
            prefix = obj.get("x_forwarded_prefix")
            xff = obj.get("x_forwarded_for")
            header_ok = prefix == "/smoke-test" and isinstance(xff, str) and bool(xff.strip())
            detail = "prefix=%r xff=%s" % (prefix, "present" if xff else "missing")
        except Exception:
            detail = "invalid JSON body"
    check("smoke-test via Caddy echoes X-Forwarded-Prefix=/smoke-test and X-Forwarded-For", header_ok, detail)


# -- shared PostgreSQL database ----------------------------------------------
def database_checks():
    section("Shared PostgreSQL database")
    script = os.path.join(ROOT, "scripts", "database-admin.sh")
    rc, out, err = run_cmd(["bash", script, "status", "--json"], timeout=30)
    data = None
    if rc == 0:
        try:
            obj = json.loads(out)
            if obj.get("ok") is True and isinstance(obj.get("data"), dict):
                data = obj["data"]
        except Exception:
            data = None
    check("database-admin.sh status --json -> 200 JSON", data is not None, (err or out).strip()[-160:])
    if data is None:
        return
    check("database container available and healthy (state=%s health=%s)" % (data.get("state"), data.get("health")),
          data.get("available") is True and data.get("state") == "running" and data.get("health") == "healthy")
    check("PostgreSQL 16 server version reported", str(data.get("version") or "").startswith("16"), "version=%r" % data.get("version"))
    check("database admin is PostgreSQL superuser (%s)" % data.get("admin_user"), data.get("admin_superuser") is True)

    roles = data.get("roles") if isinstance(data.get("roles"), list) else []
    bad_roles = []
    for role in roles:
        if not (role.get("login") is True and role.get("createdb") is True
                and role.get("superuser") is False and int(role.get("connection_limit", -9)) == 20):
            bad_roles.append(str(role.get("role")))
    check("all app_* roles are LOGIN+CREATEDB, non-superuser, conn limit 20 (%d roles)" % len(roles),
          not bad_roles, "bad=%s" % ",".join(bad_roles))

    dbs = data.get("databases") if isinstance(data.get("databases"), list) else []
    bad_dbs = []
    for db in dbs:
        owner = str(db.get("owner") or "")
        if not (owner.startswith("app_") and owner == str(db.get("database") or "")
                and db.get("public_connect_revoked") is True):
            bad_dbs.append(str(db.get("database")))
    check("all app_* databases are owner-only and PUBLIC CONNECT revoked (%d databases)" % len(dbs),
          not bad_dbs, "bad=%s" % ",".join(bad_dbs))

    apps = data.get("apps") if isinstance(data.get("apps"), list) else []
    expected = sorted("app_" + str(a.get("app")) for a in apps if a.get("db_mode") == "postgres")
    actual_roles = sorted(str(r.get("role")) for r in roles)
    missing_roles = [name for name in expected if name not in actual_roles]
    check("every DB_MODE=postgres app has a provisioned role (%d postgres apps)" % len(expected),
          not missing_roles, "missing=%s" % ",".join(missing_roles))

    postgres_env = os.path.join(ROOT, "config", "database", "postgres.env")
    try:
        env_mode = stat.S_IMODE(os.stat(postgres_env).st_mode)
    except OSError:
        env_mode = None
    check("database admin env file exists with mode 600", env_mode == 0o600,
          "mode=%s" % (oct(env_mode) if env_mode is not None else "missing"))
    try:
        env_text = open(postgres_env, "r", encoding="utf-8").read()
    except OSError:
        env_text = ""
    check("database admin password configured (no placeholder)",
          "POSTGRES_ADMIN_PASSWORD=" in env_text and "CHANGE_ME" not in env_text)

    rc, out, err = run_cmd(["bash", script, "selftest", "--json"], timeout=120)
    selftest_ok = False
    if rc == 0:
        try:
            obj = json.loads(out)
            d = obj.get("data") or {}
            selftest_ok = (obj.get("ok") is True and d.get("isolation") is True
                           and d.get("cross_connection_blocked") is True and d.get("cleanup") is True)
        except Exception:
            selftest_ok = False
    check("database selftest: role isolation + cleanup", selftest_ok, (err or out).strip()[-200:])


# -- container runtime policy ------------------------------------------------
def evaluate_container(info):
    problems = []
    host = info.get("HostConfig") or {}
    cfg = info.get("Config") or {}
    if host.get("Privileged") is True:
        problems.append("privileged is true")
    if str(host.get("NetworkMode") or "") == "host":
        problems.append("network_mode host")
    if host.get("PublishAllPorts") is True:
        problems.append("publish-all-ports enabled")
    if int(host.get("Memory") or 0) <= 0:
        problems.append("mem_limit missing")
    if not (int(host.get("NanoCpus") or 0) > 0 or int(host.get("CpuQuota") or 0) > 0):
        problems.append("cpus limit missing")
    restart = str((host.get("RestartPolicy") or {}).get("Name") or "")
    if restart != "unless-stopped":
        problems.append("restart policy %r != unless-stopped" % restart)
    hc = cfg.get("Healthcheck") or {}
    hc_test = hc.get("Test")
    if not hc or hc_test in (None, [], ["NONE"]):
        problems.append("healthcheck missing")
    if any("docker.sock" in str(bind) for bind in (host.get("Binds") or [])):
        problems.append("mounts docker.sock")
    if any(str(m.get("Source") or "").endswith("/docker.sock") for m in (info.get("Mounts") or [])):
        problems.append("mounts docker.sock")
    ports = (info.get("NetworkSettings") or {}).get("Ports") or {}
    for cport, bindings in ports.items():
        for binding in (bindings or []):
            if isinstance(binding, dict) and binding.get("HostIp") != "127.0.0.1":
                problems.append("%s bound to %r (need 127.0.0.1)" % (cport, binding.get("HostIp")))
    return problems


def container_policy_checks():
    section("Container runtime policy")
    rc, out, err = run_cmd(["docker", "ps", "-aq"], timeout=20)
    if rc != 0:
        failed("docker ps -aq failed (daemon unavailable?)")
        return
    ids = [line.strip() for line in out.splitlines() if line.strip()]
    if not ids:
        skipped("no containers present for runtime policy check")
        return
    names = []
    all_ok = True
    for cid in ids:
        irc, iout, ierr = run_cmd(["docker", "inspect", cid], timeout=20)
        if irc != 0:
            failed("docker inspect failed for container %s" % cid[:12])
            all_ok = False
            continue
        try:
            info = json.loads(iout)[0]
        except Exception:
            failed("invalid docker inspect JSON for %s" % cid[:12])
            all_ok = False
            continue
        name = str(info.get("Name") or cid[:12]).lstrip("/")
        names.append(name)
        problems = evaluate_container(info)
        if problems:
            all_ok = False
            for problem in problems:
                failed("container policy %s: %s" % (name, problem))
    if all_ok:
        passed("container runtime policy passed for %d container(s): %s" % (len(set(names)), ", ".join(sorted(set(names)))))


# -- HTTP, dashboard & wrapper API -------------------------------------------
def http_checks():
    section("HTTP endpoints, authentication & static dashboard")
    pub = "http://127.0.0.1:%d" % PUBLIC_PORT
    priv = "http://127.0.0.1:%d" % PRIVATE_PORT
    wrap = "http://127.0.0.1:%d" % WRAPPER_PORT

    code, _ = http_get(pub + "/health")
    check("public Caddy listener /health -> 200", code == 200, "got HTTP %s" % code)
    code, body = http_get(pub + "/admin/")
    check("public Caddy does not serve the admin dashboard",
          "Homelab Admin" not in body and "API_BASE" not in body, "got HTTP %s" % code)
    token = load_token(ENV_FILE)
    code, body = http_get(pub + "/admin/api/docker/status", token=token or None)
    wrapper_leak = False
    try:
        obj = json.loads(body)
        wrapper_leak = isinstance(obj, dict) and "ok" in obj and ("action" in obj or "error" in obj)
    except Exception:
        wrapper_leak = False
    check("public Caddy does not proxy /admin/api/* to the wrapper", not wrapper_leak, "got HTTP %s" % code)

    code, _ = http_get(priv + "/health")
    check("private Caddy listener /health -> 200", code == 200, "got HTTP %s" % code)

    code, body = http_get(priv + "/admin/")
    check("private /admin/ serves static dashboard", code == 200 and "Homelab Admin" in body and "app.js" in body, "got HTTP %s" % code)
    code_js, body_js = http_get(priv + "/admin/app.js")
    code_css, _ = http_get(priv + "/admin/style.css")
    check("private /admin/ serves static assets app.js + style.css", code_js == 200 and code_css == 200 and "API_BASE" in body_js)

    code, body = http_get(wrap + "/health")
    wrapper_ok = False
    if code == 200:
        try:
            wrapper_ok = json.loads(body).get("ok") is True
        except Exception:
            wrapper_ok = False
    check("wrapper loopback /health -> JSON ok", wrapper_ok, "got HTTP %s" % code)

    code, _ = http_get(priv + "/admin/api/docker/status")
    check("private /admin/api/* without token -> 401", code == 401, "got HTTP %s" % code)
    code, _ = http_get(priv + "/admin/api/docker/status", token="invalid-token")
    check("private /admin/api/* with invalid token -> 401", code == 401, "got HTTP %s" % code)

    if not token:
        token = load_token(ENV_FILE)
    if not token:
        skipped("authenticated API checks (no readable admin token)")
        return

    code, body = http_get(priv + "/admin/api/docker/status", token=token)
    data = None
    if code == 200:
        try:
            obj = json.loads(body)
            if obj.get("ok") is True and isinstance(obj.get("data"), dict):
                data = obj["data"]
        except Exception:
            data = None
    check("authenticated /admin/api/docker/status -> 200 JSON", data is not None, "got HTTP %s" % code)
    if data is not None:
        used = data.get("ram_budget_used_mb")
        budget = data.get("ram_budget_mb")
        within = isinstance(used, int) and isinstance(budget, int) and budget > 0 and 0 <= used <= budget
        check("app RAM limits within budget (%s/%s MB)" % (used, budget), within)
        check("wrapper reports Docker daemon available", data.get("docker_available") is True)
        if data.get("disk_warn") is True:
            print("  [WARN] disk usage >= %s%% (cleanup-disk.sh is scheduled)" % data.get("disk_warn_pct", 80), flush=True)

    code, body = http_get(priv + "/admin/api/sysinfo", token=token)
    sysinfo_ok = False
    if code == 200:
        try:
            obj = json.loads(body)
            sysinfo_ok = obj.get("ok") is True and isinstance(obj.get("data"), dict) and bool(obj["data"].get("hostname"))
        except Exception:
            sysinfo_ok = False
    check("authenticated /admin/api/sysinfo -> 200 JSON", sysinfo_ok, "got HTTP %s" % code)

    code, body = http_get(priv + "/admin/api/database/status", token=token)
    db_ok = False
    if code == 200:
        try:
            obj = json.loads(body)
            d = obj.get("data") or {}
            db_ok = obj.get("ok") is True and isinstance(d, dict) and d.get("available") is True
            if "POSTGRES_ADMIN_PASSWORD" in body:
                db_ok = False
        except Exception:
            db_ok = False
    check("authenticated /admin/api/database/status -> 200 JSON, no secrets", db_ok, "got HTTP %s" % code)


def main():
    static_checks()
    service_checks()
    port_checks()
    ufw_checks()
    ssh_tailscale_checks()
    database_checks()
    e2e_smoke_test()
    container_policy_checks()
    http_checks()

    section("Summary")
    print("PASS=%d FAIL=%d SKIP=%d" % (len(PASSED), len(FAILED), len(SKIPPED)), flush=True)
    if FAILED:
        print("verify_setup: FAILED", flush=True)
        return 1
    print("verify_setup: OK", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())



