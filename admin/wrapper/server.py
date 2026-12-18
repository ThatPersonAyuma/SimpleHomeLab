#!/usr/bin/env python3
"""Homelab Admin API wrapper.

Python 3 standard library only. Binds 127.0.0.1:4002 and is exposed only via
the private Caddy listener (:8081) under /admin/api/* -> stripped to /*.

All host mutations are delegated to allowlisted scripts using
subprocess.run([...], shell=False) with strict input validation, a bearer token
compared with hmac.compare_digest, a request-body limit, confirmation flags on
destructive operations, and JSON audit logging.
"""

import hmac
import json
import os
import re
import stat
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlparse

try:
    from .ops import (
        ScriptRunner,
        ValidationError,
        is_mode_600,
        load_env_file,
        validate_app,
        validate_confirm,
        validate_cpus,
        validate_db_mode,
        validate_image,
        validate_lines,
        validate_mem,
        validate_port,
        validate_tier,
    )
except ImportError:  # executed directly as a script
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from ops import (  # type: ignore
        ScriptRunner,
        ValidationError,
        is_mode_600,
        load_env_file,
        validate_app,
        validate_confirm,
        validate_cpus,
        validate_db_mode,
        validate_image,
        validate_lines,
        validate_mem,
        validate_port,
        validate_tier,
    )


class BodyTooLargeError(Exception):
    pass


class NotFoundError(Exception):
    pass


class MethodNotAllowedError(Exception):
    pass


def _env_int(name, default):
    raw = os.environ.get(name)
    if raw is None or raw == "":
        return default
    try:
        return int(raw)
    except ValueError:
        return default


def _env_bool(name, default):
    raw = os.environ.get(name)
    if raw is None or raw == "":
        return default
    return raw.strip().lower() in ("1", "true", "yes", "on")


class AppConfig(object):
    def __init__(
        self,
        token="",
        token_file="",
        scripts_dir="/opt/homelab/scripts",
        audit_log="/opt/homelab/data/admin-audit.log",
        host="127.0.0.1",
        port=4002,
        use_sudo=True,
        max_body=65536,
        timeout=30,
        test_mode=False,
    ):
        self.token = token
        self.token_file = token_file
        self.scripts_dir = scripts_dir
        self.audit_log = audit_log
        self.host = host
        self.port = int(port)
        self.use_sudo = bool(use_sudo)
        self.max_body = int(max_body)
        self.timeout = int(timeout)
        self.test_mode = bool(test_mode)

    @classmethod
    def from_env(cls):
        root = os.environ.get("HOMELAB_ROOT", "/opt/homelab")
        return cls(
            token=os.environ.get("ADMIN_WRAPPER_TOKEN", ""),
            token_file=os.environ.get(
                "ADMIN_WRAPPER_TOKEN_FILE",
                os.path.join(root, "config", "admin-wrapper.env"),
            ),
            scripts_dir=os.environ.get(
                "ADMIN_SCRIPTS_DIR", os.path.join(root, "scripts")
            ),
            audit_log=os.environ.get(
                "ADMIN_AUDIT_LOG", os.path.join(root, "data", "admin-audit.log")
            ),
            host=os.environ.get("ADMIN_WRAPPER_HOST", "127.0.0.1"),
            port=_env_int("ADMIN_WRAPPER_PORT", 4002),
            use_sudo=_env_bool("ADMIN_WRAPPER_USE_SUDO", True),
            max_body=_env_int("ADMIN_MAX_BODY_BYTES", 65536),
            timeout=_env_int("ADMIN_SUBPROCESS_TIMEOUT", 30),
            test_mode=_env_bool("ADMIN_TEST_MODE", False),
        )


def resolve_token(config):
    """Resolve the bearer token from env or the mode-600 env file.

    Raises RuntimeError if the token file exists but is group/world readable
    outside test mode.
    """
    token = (config.token or os.environ.get("ADMIN_WRAPPER_TOKEN", "")).strip()
    path = config.token_file
    if path and os.path.isfile(path):
        if not config.test_mode and not is_mode_600(path):
            raise RuntimeError(
                "token file must be mode 600 (chmod 600 %s)" % path
            )
        if not token:
            token = load_env_file(path).get("ADMIN_WRAPPER_TOKEN", "").strip()
    return token


def startup_error(config):
    """Return a refusal reason, or None if the wrapper can start."""
    if config.test_mode:
        return None
    if config.host != "127.0.0.1":
        return "bind host must be 127.0.0.1"
    if config.token_file and os.path.isfile(config.token_file):
        if not is_mode_600(config.token_file):
            return "token file must be mode 600"
    if not config.token:
        return "ADMIN_WRAPPER_TOKEN is empty"
    return None


class AdminHandler(BaseHTTPRequestHandler):
    server_version = "homelab-admin/1.0"

    # -- HTTP method entry points ------------------------------------------
    def do_GET(self):
        self._dispatch("GET")

    def do_POST(self):
        self._dispatch("POST")

    def do_DELETE(self):
        self._dispatch("DELETE")

    def do_PATCH(self):
        self._dispatch("PATCH")

    def do_PUT(self):
        self._dispatch("PUT")

    # -- helpers ------------------------------------------------------------
    def _send_json(self, status, payload):
        data = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode(
            "utf-8"
        )
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'")
        if status == 401:
            self.send_header("WWW-Authenticate", 'Bearer realm="homelab-admin"')
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _path_and_query(self):
        parsed = urlparse(self.path)
        path = unquote(parsed.path or "/")
        if path in ("/admin/api", "/admin/api/"):
            path = "/"
        elif path.startswith("/admin/api/"):
            path = path[len("/admin/api"):]
        return path, parse_qs(parsed.query)

    def _authorized(self):
        token = self.server.app_token
        if not token:
            return False
        header = self.headers.get("Authorization", "")
        if not header.startswith("Bearer "):
            return False
        provided = header[len("Bearer "):].strip()
        if not provided:
            return False
        return hmac.compare_digest(
            token.encode("utf-8"), provided.encode("utf-8")
        )

    def _read_json_body(self):
        length_header = self.headers.get("Content-Length")
        if length_header is None:
            return {}
        try:
            length = int(length_header)
        except ValueError:
            raise ValidationError("invalid Content-Length header")
        if length < 0:
            raise ValidationError("invalid Content-Length header")
        if length > self.server.config.max_body:
            raise BodyTooLargeError()
        if length == 0:
            return {}
        raw = self.rfile.read(length)
        if len(raw) > self.server.config.max_body:
            raise BodyTooLargeError()
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            raise ValidationError("request body must be UTF-8 JSON")
        try:
            data = json.loads(text)
        except ValueError:
            raise ValidationError("request body must be valid JSON")
        if not isinstance(data, dict):
            raise ValidationError("JSON body must be an object")
        return data

    def _audit(self, action, target, message, ok=True):
        client = "unknown"
        try:
            client = self.client_address[0]
        except (IndexError, TypeError):
            pass
        entry = {
            "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "actor": "api:%s" % client,
            "action": str(action)[:160],
            "target": str(target)[:200],
            "ok": bool(ok),
            "message": str(message)[:500],
        }
        path = self.server.config.audit_log
        try:
            directory = os.path.dirname(path)
            if directory and not os.path.isdir(directory):
                os.makedirs(directory, exist_ok=True)
            with open(path, "a", encoding="utf-8") as handle:
                handle.write(
                    json.dumps(entry, sort_keys=True, separators=(",", ":")) + "\n"
                )
        except OSError as exc:
            sys.stderr.write("admin-wrapper audit write failed: %s\n" % exc)

    # -- dispatch -----------------------------------------------------------
    def _dispatch(self, method):
        path, query = self._path_and_query()

        if method == "GET" and path == "/health":
            self._send_json(
                200,
                {"ok": True, "status": "ok", "service": "homelab-admin"},
            )
            return

        if not self._authorized():
            self._audit("auth", path, "unauthorized request", ok=False)
            self._send_json(
                401,
                {
                    "ok": False,
                    "error": "unauthorized",
                    "message": "missing or invalid bearer token",
                },
            )
            return

        action = "%s %s" % (method, path)
        target = path
        try:
            status, payload, action, target = self._route(method, path, query)
            ok = bool(payload.get("ok", status < 400))
            message = payload.get("message") or payload.get("error") or ""
            self._audit(action, target, message, ok=ok)
            self._send_json(status, payload)
        except BodyTooLargeError:
            self._audit(action, target, "request body too large", ok=False)
            self._send_json(
                413,
                {
                    "ok": False,
                    "error": "payload_too_large",
                    "message": "request body exceeds limit",
                },
            )
        except NotFoundError:
            self._audit(action, target, "not found", ok=False)
            self._send_json(
                404, {"ok": False, "error": "not_found", "message": "not found"}
            )
        except MethodNotAllowedError:
            self._audit(action, target, "method not allowed", ok=False)
            self._send_json(
                405,
                {
                    "ok": False,
                    "error": "method_not_allowed",
                    "message": "method not allowed",
                },
            )
        except ValidationError as exc:
            self._audit(action, target, str(exc), ok=False)
            self._send_json(
                400,
                {
                    "ok": False,
                    "error": "validation_error",
                    "message": str(exc),
                },
            )
        except Exception as exc:  # never leak internals to the client
            self._audit(
                action, target, "internal error: %s" % type(exc).__name__, ok=False
            )
            sys.stderr.write("admin-wrapper internal error: %r\n" % (exc,))
            self._send_json(
                500,
                {
                    "ok": False,
                    "error": "internal_error",
                    "message": "internal server error",
                },
            )

    def _run_script(self, script, args, action, target):
        runner = self.server.runner
        rc, out, err = runner.run(script, args)
        parsed = None
        text = (out or "").strip()
        if text:
            try:
                parsed = json.loads(text)
            except ValueError:
                parsed = None
        if isinstance(parsed, dict) and "ok" in parsed:
            if rc == 0 and parsed.get("ok") is True:
                return 200, parsed, action, target
            payload = dict(parsed)
            payload["ok"] = False
            payload.setdefault("error", "script_error")
            payload["exit_code"] = rc
            return 502, payload, action, target
        if script == "deploy-app.sh" and rc == 0:
            message = text[-500:] if text else "ok"
            return (
                200,
                {
                    "ok": True,
                    "action": action,
                    "target": target,
                    "message": message,
                    "data": {},
                },
                action,
                target,
            )
        detail = (err or out or "").strip()[-500:]
        return (
            502,
            {
                "ok": False,
                "error": "script_failed",
                "action": action,
                "target": target,
                "message": detail or "script failed",
                "exit_code": rc,
            },
            action,
            target,
        )

    def _read_audit(self, lines):
        entries = []
        path = self.server.config.audit_log
        try:
            with open(path, "r", encoding="utf-8") as handle:
                raw_lines = handle.readlines()[-lines:]
            for line in raw_lines:
                try:
                    entries.append(json.loads(line))
                except ValueError:
                    continue
        except OSError:
            entries = []
        return (
            200,
            {
                "ok": True,
                "action": "audit",
                "target": "admin-audit.log",
                "message": "audit log tail",
                "data": entries,
            },
            "docker-audit",
            "admin-audit.log",
        )

    def _route(self, method, path, query):
        if method == "GET":
            if path == "/sysinfo":
                return self._run_script(
                    "sysinfo.sh", ["--json"], "sysinfo", "host"
                )
            if path == "/docker/status":
                return self._run_script(
                    "docker-admin.sh",
                    ["status", "--json"],
                    "docker-status",
                    "docker",
                )
            if path == "/docker/images":
                return self._run_script(
                    "docker-admin.sh",
                    ["images", "list", "--json"],
                    "docker-images-list",
                    "images",
                )
            if path == "/docker/containers":
                return self._run_script(
                    "docker-admin.sh",
                    ["containers", "list", "--json"],
                    "docker-containers-list",
                    "containers",
                )
            if path == "/docker/audit":
                raw_lines = query.get("lines", ["50"])[0]
                lines = validate_lines(raw_lines)
                return self._read_audit(lines)
            if path == "/database/status":
                return self._run_script(
                    "database-admin.sh",
                    ["status", "--json"],
                    "database-status",
                    "postgres",
                )
            raise NotFoundError()

        if method == "POST":
            if path == "/docker/images/pull":
                body = self._read_json_body()
                image = validate_image(body.get("image"))
                return self._run_script(
                    "docker-admin.sh",
                    ["images", "pull", image, "--json"],
                    "docker-images-pull",
                    image,
                )
            if path == "/docker/images/prune":
                body = self._read_json_body()
                validate_confirm(body)
                return self._run_script(
                    "docker-admin.sh",
                    ["images", "prune", "--json"],
                    "docker-images-prune",
                    "dangling",
                )
            if path == "/docker/apps":
                return self._create_app()
            if path == "/database/ensure":
                body = self._read_json_body()
                app = validate_app(body.get("app"))
                return self._run_script(
                    "database-admin.sh",
                    ["ensure", app, "--json"],
                    "database-ensure",
                    app,
                )
            if path == "/database/rotate":
                body = self._read_json_body()
                app = validate_app(body.get("app"))
                validate_confirm(body)
                return self._run_script(
                    "database-admin.sh",
                    ["rotate", app, "--json"],
                    "database-rotate",
                    app,
                )
            match = re.match(
                r"^/docker/containers/([^/]+)/(start|stop|restart)$", path
            )
            if match:
                name = validate_app(match.group(1))
                action = match.group(2)
                return self._run_script(
                    "docker-admin.sh",
                    ["containers", action, name, "--json"],
                    "docker-containers-%s" % action,
                    name,
                )
            raise NotFoundError()

        if method == "DELETE":
            if path == "/docker/images":
                body = self._read_json_body()
                validate_confirm(body)
                image = validate_image(body.get("image"))
                return self._run_script(
                    "docker-admin.sh",
                    ["images", "rm", image, "--json"],
                    "docker-images-rm",
                    image,
                )
            match = re.match(r"^/docker/containers/([^/]+)$", path)
            if match:
                name = validate_app(match.group(1))
                body = self._read_json_body()
                validate_confirm(body)
                return self._run_script(
                    "docker-admin.sh",
                    ["containers", "rm", name, "--json"],
                    "docker-containers-rm",
                    name,
                )
            raise NotFoundError()

        if method == "PATCH":
            match = re.match(r"^/docker/containers/([^/]+)/limits$", path)
            if match:
                name = validate_app(match.group(1))
                body = self._read_json_body()
                mem_limit = validate_mem(body.get("mem_limit"))
                cpus = validate_cpus(body.get("cpus"))
                return self._run_script(
                    "docker-admin.sh",
                    ["limits", name, mem_limit, cpus, "--json"],
                    "docker-containers-limits",
                    name,
                )
            raise NotFoundError()

        raise MethodNotAllowedError()

    def _create_app(self):
        body = self._read_json_body()
        app = validate_app(body.get("app"))
        image = validate_image(body.get("image"))
        port = validate_port(body.get("port"), "port")
        container_port = validate_port(
            body.get("container_port", 8000), "container_port"
        )
        mem_limit = validate_mem(body.get("mem_limit", "256m"))
        cpus = validate_cpus(body.get("cpus", "0.50"))
        tier = validate_tier(body.get("tier", "public"))
        db_mode = validate_db_mode(body.get("db_mode", "sqlite"))
        deploy = body.get("deploy", False)
        if deploy not in (True, False, "true", "false"):
            raise ValidationError("deploy must be a boolean")
        deploy = deploy in (True, "true")

        args = [
            "create",
            app,
            "--image",
            image,
            "--port",
            str(port),
            "--container-port",
            str(container_port),
            "--mem",
            mem_limit,
            "--cpus",
            cpus,
            "--tier",
            tier,
            "--db-mode",
            db_mode,
            "--json",
        ]
        status, payload, action, target = self._run_script(
            "docker-admin.sh", args, "docker-app-create", app
        )
        if status == 200 and payload.get("ok") and deploy:
            rc, out, err = self.server.runner.run(
                "deploy-app.sh", ["deploy", app, "--tier", tier]
            )
            if rc != 0:
                detail = (err or out or "deploy failed").strip()[-500:]
                return (
                    502,
                    {
                        "ok": False,
                        "error": "deploy_failed",
                        "action": "docker-app-deploy",
                        "target": app,
                        "message": detail,
                        "data": payload.get("data", {}),
                        "exit_code": rc,
                    },
                    "docker-app-deploy",
                    app,
                )
            data = payload.setdefault("data", {})
            if isinstance(data, dict):
                data["deployed"] = True
            payload["message"] = "app created and deployed"
            return status, payload, "docker-app-create", app
        return status, payload, action, target

    def log_message(self, fmt, *args):
        # Keep access logging minimal; actions are recorded in the audit log.
        sys.stderr.write(
            "admin-wrapper %s - %s\n" % (self.address_string(), fmt % args)
        )


class AdminHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, address, config, runner):
        self.config = config
        self.runner = runner
        self.app_token = config.token
        ThreadingHTTPServer.__init__(self, address, AdminHandler)


def create_server(host, port, config, runner=None):
    if host != "127.0.0.1" and not config.test_mode:
        raise ValueError("wrapper must bind to 127.0.0.1 only")
    if runner is None:
        runner = ScriptRunner(
            config.scripts_dir,
            use_sudo=config.use_sudo,
            timeout=config.timeout,
        )
    return AdminHTTPServer((host, int(port)), config, runner)


def main(argv=None):
    del argv
    config = AppConfig.from_env()
    try:
        config.token = resolve_token(config)
    except RuntimeError as exc:
        sys.stderr.write("refusing to start: %s\n" % exc)
        return 2
    error = startup_error(config)
    if error:
        sys.stderr.write("refusing to start: %s\n" % error)
        return 2
    server = create_server(config.host, config.port, config)
    sys.stderr.write(
        "homelab-admin wrapper listening on http://%s:%d\n"
        % (config.host, config.port)
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
