"""Lightweight unit tests for admin/wrapper using dummy scripts.

Run: python3 -m unittest discover -s admin/wrapper/tests -v
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock
from urllib import error as urlerror
from urllib import request as urlrequest

WRAPPER_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if WRAPPER_DIR not in sys.path:
    sys.path.insert(0, WRAPPER_DIR)

import ops  # noqa: E402
import server  # noqa: E402

DOCKER_STUB = """#!/usr/bin/env bash
printf 'docker-admin %s\\n' "$*" >> "${ARG_LOG:-/dev/null}"
printf '{"ok":true,"action":"dummy","target":"","message":"dummy ok","data":{"args":"%s"}}\\n' "$*"
"""

SYSINFO_STUB = """#!/usr/bin/env bash
printf 'sysinfo %s\\n' "$*" >> "${ARG_LOG:-/dev/null}"
printf '{"ok":true,"action":"sysinfo","target":"host","message":"ok","data":{"kernel":"test-kernel","ram_budget_mb":2560}}\\n'
"""

DEPLOY_STUB = """#!/usr/bin/env bash
printf 'deploy-app %s\\n' "$*" >> "${ARG_LOG:-/dev/null}"
printf 'deployed\\n'
"""

DATABASE_STUB = """#!/usr/bin/env bash
printf 'database-admin %s\\n' "$*" >> "${ARG_LOG:-/dev/null}"
printf '{"ok":true,"action":"database-dummy","target":"postgres","message":"database ok","data":{"available":true,"apps":[]}}\\n'
"""


class WrapperTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="homelab-wrapper-test-")
        self.arglog = os.path.join(self.tmp, "args.log")
        self.audit_path = os.path.join(self.tmp, "admin-audit.log")
        self._write_script("docker-admin.sh", DOCKER_STUB)
        self._write_script("sysinfo.sh", SYSINFO_STUB)
        self._write_script("deploy-app.sh", DEPLOY_STUB)
        self._write_script("database-admin.sh", DATABASE_STUB)

        self._old_arglog = os.environ.get("ARG_LOG")
        os.environ["ARG_LOG"] = self.arglog

        self.config = server.AppConfig(
            token="test-token-123",
            token_file="",
            scripts_dir=self.tmp,
            audit_log=self.audit_path,
            host="127.0.0.1",
            port=0,
            use_sudo=False,
            max_body=256,
            timeout=5,
            test_mode=True,
        )
        self.runner = ops.ScriptRunner(self.tmp, use_sudo=False, timeout=5)
        self.httpd = server.create_server(
            "127.0.0.1", 0, self.config, self.runner
        )
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(
            target=self.httpd.serve_forever, daemon=True
        )
        self.thread.start()

    def tearDown(self):
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=5)
        if self._old_arglog is None:
            os.environ.pop("ARG_LOG", None)
        else:
            os.environ["ARG_LOG"] = self._old_arglog
        shutil.rmtree(self.tmp, ignore_errors=True)

    # -- helpers ------------------------------------------------------------
    def _write_script(self, name, content):
        path = os.path.join(self.tmp, name)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(content)
        os.chmod(path, 0o755)

    def _request(self, method, path, body=None, token="test-token-123",
                 raw_body=None, no_auth=False):
        url = "http://127.0.0.1:%d%s" % (self.port, path)
        data = None
        if raw_body is not None:
            data = raw_body
        elif body is not None:
            data = json.dumps(body).encode("utf-8")
        req = urlrequest.Request(url, data=data, method=method)
        if not no_auth and token is not None:
            req.add_header("Authorization", "Bearer " + token)
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            with urlrequest.urlopen(req, timeout=5) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
                return resp.status, payload, dict(resp.headers)
        except urlerror.HTTPError as exc:
            raw = exc.read().decode("utf-8")
            try:
                payload = json.loads(raw)
            except ValueError:
                payload = {"raw": raw}
            return exc.code, payload, dict(exc.headers)

    def _read_arglog(self):
        if not os.path.isfile(self.arglog):
            return []
        with open(self.arglog, "r", encoding="utf-8") as handle:
            return [line.strip() for line in handle if line.strip()]

    def _read_audit(self):
        entries = []
        if not os.path.isfile(self.audit_path):
            return entries
        with open(self.audit_path, "r", encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if line:
                    entries.append(json.loads(line))
        return entries

    # -- tests --------------------------------------------------------------
    def test_health_returns_200_without_auth_and_security_headers(self):
        status, payload, headers = self._request(
            "GET", "/health", token=None, no_auth=True
        )
        self.assertEqual(status, 200)
        self.assertTrue(payload["ok"])
        self.assertEqual(payload["status"], "ok")
        self.assertNotIn("token", json.dumps(payload).lower())
        lowered = {k.lower(): v for k, v in headers.items()}
        self.assertEqual(lowered.get("cache-control"), "no-store")
        self.assertEqual(lowered.get("x-content-type-options"), "nosniff")

    def test_protected_endpoint_rejects_missing_and_wrong_token(self):
        status, payload, _ = self._request(
            "GET", "/sysinfo", token=None, no_auth=True
        )
        self.assertEqual(status, 401)
        self.assertEqual(payload["error"], "unauthorized")

        status, payload, _ = self._request("GET", "/sysinfo", token="wrong")
        self.assertEqual(status, 401)
        self.assertFalse(payload["ok"])

        status, payload, _ = self._request("GET", "/sysinfo")
        self.assertEqual(status, 200)
        self.assertEqual(payload["data"]["kernel"], "test-kernel")
        self.assertIn("sysinfo --json", self._read_arglog())

    def test_runner_always_uses_shell_false_and_list_args(self):
        fake = subprocess.CompletedProcess(
            args=[], returncode=0, stdout='{"ok":true}', stderr=""
        )
        with mock.patch.object(ops.subprocess, "run", return_value=fake) as run_mock:
            rc, out, _err = self.runner.run(
                "docker-admin.sh", ["status", "--json"]
            )
        self.assertEqual(rc, 0)
        self.assertEqual(out, '{"ok":true}')
        call_args, call_kwargs = run_mock.call_args
        self.assertIs(call_kwargs.get("shell"), False)
        self.assertIsInstance(call_args[0], list)
        self.assertIn("docker-admin.sh", call_args[0][0])
        self.assertIn("timeout", call_kwargs)

    def test_unallowlisted_script_is_rejected(self):
        with self.assertRaises(ops.ValidationError):
            self.runner.build_command("/bin/sh", ["-c", "id"])

    def test_invalid_input_and_shell_injection_rejected(self):
        before = self._read_arglog()
        status, payload, _ = self._request(
            "POST",
            "/docker/images/pull",
            body={"image": "nginx:latest; touch /tmp/pwned"},
        )
        self.assertEqual(status, 400)
        self.assertEqual(payload["error"], "validation_error")

        status, payload, _ = self._request(
            "POST",
            "/docker/apps",
            body={
                "app": "bad;name",
                "image": "nginx:alpine",
                "port": 3010,
            },
        )
        self.assertEqual(status, 400)

        status, payload, _ = self._request(
            "POST", "/docker/containers/BadName%3Brm/start"
        )
        self.assertEqual(status, 400)

        status, payload, _ = self._request(
            "PATCH",
            "/docker/containers/foo/limits",
            body={"mem_limit": "128m", "cpus": "0.5; rm -rf /"},
        )
        self.assertEqual(status, 400)

        self.assertEqual(before, self._read_arglog())

    def test_destructive_actions_require_explicit_confirmation(self):
        status, payload, _ = self._request(
            "POST", "/docker/images/prune", body={}
        )
        self.assertEqual(status, 400)
        self.assertIn("confirmation", payload["message"].lower())

        status, payload, _ = self._request(
            "DELETE", "/docker/images", body={"image": "nginx:alpine"}
        )
        self.assertEqual(status, 400)

        status, payload, _ = self._request(
            "DELETE", "/docker/containers/foo", body={"confirm": False}
        )
        self.assertEqual(status, 400)
        self.assertEqual(self._read_arglog(), [])

        status, payload, _ = self._request(
            "POST", "/docker/images/prune", body={"confirm": True}
        )
        self.assertEqual(status, 200)
        status, payload, _ = self._request(
            "DELETE",
            "/docker/images",
            body={"image": "nginx:alpine", "confirm": True},
        )
        self.assertEqual(status, 200)
        status, payload, _ = self._request(
            "DELETE", "/docker/containers/foo", body={"confirm": True}
        )
        self.assertEqual(status, 200)
        log = self._read_arglog()
        self.assertIn("docker-admin images prune --json", log)
        self.assertIn("docker-admin images rm nginx:alpine --json", log)
        self.assertIn("docker-admin containers rm foo --json", log)

    def test_body_size_limit_returns_structured_413(self):
        raw = b'{"image":"' + b"a" * 400 + b'"}'
        status, payload, _ = self._request(
            "POST", "/docker/images/pull", raw_body=raw
        )
        self.assertEqual(status, 413)
        self.assertEqual(payload["error"], "payload_too_large")
        self.assertFalse(payload["ok"])

    def test_invalid_json_returns_structured_400(self):
        status, payload, _ = self._request(
            "POST", "/docker/images/pull", raw_body=b"{not json"
        )
        self.assertEqual(status, 400)
        self.assertEqual(payload["error"], "validation_error")

    def test_limits_and_create_valid_requests_execute(self):
        status, payload, _ = self._request(
            "PATCH",
            "/docker/containers/foo/limits",
            body={"mem_limit": "128m", "cpus": "0.5"},
        )
        self.assertEqual(status, 200)
        self.assertIn("docker-admin limits foo 128m 0.5 --json", self._read_arglog())

        status, payload, _ = self._request(
            "POST",
            "/docker/apps",
            body={
                "app": "myapp",
                "image": "nginx:alpine",
                "port": 3010,
                "container_port": 80,
                "mem_limit": "128m",
                "cpus": "0.25",
                "tier": "public",
                "deploy": True,
            },
        )
        self.assertEqual(status, 200)
        self.assertTrue(payload["ok"])
        log = self._read_arglog()
        self.assertTrue(
            any("docker-admin create myapp" in line for line in log), log
        )
        self.assertIn("deploy-app deploy myapp --tier public", log)

    def test_database_endpoints_and_confirmation(self):
        status, payload, _ = self._request("GET", "/database/status")
        self.assertEqual(status, 200)
        self.assertIn("database-admin status --json", self._read_arglog())

        status, payload, _ = self._request(
            "POST", "/database/ensure", body={"app": "myapp"}
        )
        self.assertEqual(status, 200)
        self.assertIn("database-admin ensure myapp --json", self._read_arglog())

        status, payload, _ = self._request(
            "POST", "/database/rotate", body={"app": "myapp"}
        )
        self.assertEqual(status, 400)
        self.assertIn("confirmation", payload["message"].lower())

        status, payload, _ = self._request(
            "POST", "/database/rotate", body={"app": "myapp", "confirm": True}
        )
        self.assertEqual(status, 200)
        self.assertIn("database-admin rotate myapp --json", self._read_arglog())

    def test_app_name_limit_and_db_mode_validation(self):
        status, payload, _ = self._request(
            "POST", "/database/ensure", body={"app": "a" * 59}
        )
        self.assertEqual(status, 400)
        self.assertEqual(payload["error"], "validation_error")

        status, payload, _ = self._request(
            "POST",
            "/docker/apps",
            body={
                "app": "myapp",
                "image": "nginx:alpine",
                "port": 3010,
                "db_mode": "mysql",
            },
        )
        self.assertEqual(status, 400)
        self.assertEqual(payload["error"], "validation_error")

        status, payload, _ = self._request(
            "POST",
            "/docker/apps",
            body={
                "app": "myapp",
                "image": "nginx:alpine",
                "port": 3010,
                "db_mode": "postgres",
            },
        )
        self.assertEqual(status, 200)
        self.assertTrue(
            any(
                "docker-admin create myapp" in line and "--db-mode postgres" in line
                for line in self._read_arglog()
            )
        )

    def test_audit_log_records_rejections_and_supports_tail(self):
        self._request("GET", "/sysinfo", token="wrong")
        self._request(
            "POST", "/docker/images/pull", body={"image": "bad image"}
        )
        self._request("GET", "/surprise")
        entries = self._read_audit()
        self.assertTrue(entries)
        self.assertTrue(any(e["ok"] is False for e in entries))
        self.assertTrue(
            any(e["action"] == "auth" for e in entries), entries
        )

        status, payload, _ = self._request(
            "GET", "/docker/audit?lines=5"
        )
        self.assertEqual(status, 200)
        self.assertIsInstance(payload["data"], list)
        self.assertLessEqual(len(payload["data"]), 5)

    def test_token_file_mode_and_startup_refusals(self):
        path = os.path.join(self.tmp, "admin-wrapper.env")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("ADMIN_WRAPPER_TOKEN=abc123\n")
        os.chmod(path, 0o644)
        cfg = server.AppConfig(
            token="", token_file=path, host="127.0.0.1", test_mode=False
        )
        old_env = os.environ.pop("ADMIN_WRAPPER_TOKEN", None)
        try:
            with self.assertRaises(RuntimeError):
                server.resolve_token(cfg)
            os.chmod(path, 0o600)
            self.assertEqual(server.resolve_token(cfg), "abc123")
            cfg.token = "abc123"
            self.assertIsNone(server.startup_error(cfg))

            cfg_empty = server.AppConfig(
                token="", token_file="", host="127.0.0.1", test_mode=False
            )
            self.assertEqual(
                server.startup_error(cfg_empty),
                "ADMIN_WRAPPER_TOKEN is empty",
            )
            cfg_bad_host = server.AppConfig(
                token="x", token_file="", host="0.0.0.0", test_mode=False
            )
            self.assertIn("127.0.0.1", server.startup_error(cfg_bad_host))
        finally:
            if old_env is not None:
                os.environ["ADMIN_WRAPPER_TOKEN"] = old_env


if __name__ == "__main__":
    unittest.main()
