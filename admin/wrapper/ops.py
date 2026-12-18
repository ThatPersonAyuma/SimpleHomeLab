"""Allowlist-driven helpers for the homelab admin wrapper.

Stdlib only. Every operation validates input against strict regexes and runs
scripts via subprocess.run([...], shell=False) with an explicit timeout.
"""

import os
import re
import stat
import subprocess

APP_NAME_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,57}$")
IMAGE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/:@-]{0,254}$")
MEM_RE = re.compile(r"^[0-9]{1,6}[bBkKmMgG]?$")
CPUS_RE = re.compile(r"^[0-9]{1,2}(\.[0-9]{1,2})?$")
PORT_RE = re.compile(r"^[0-9]{1,5}$")

TIERS = ("public", "private")
DB_MODES = ("sqlite", "postgres")
CONTAINER_ACTIONS = ("start", "stop", "restart")
ALLOWED_SCRIPTS = (
    "docker-admin.sh",
    "sysinfo.sh",
    "deploy-app.sh",
    "database-admin.sh",
)


class ValidationError(ValueError):
    """Raised when caller input fails allowlist/regex validation."""


def _require_str(value, name):
    if not isinstance(value, str) or not value:
        raise ValidationError("%s must be a non-empty string" % name)
    return value


def validate_app(value):
    value = _require_str(value, "app/container name")
    if not APP_NAME_RE.match(value):
        raise ValidationError(
            "invalid app/container name (must match ^[a-z0-9][a-z0-9_-]*$, max 58 chars)"
        )
    return value


def validate_image(value):
    value = _require_str(value, "image")
    if ".." in value or not IMAGE_RE.match(value):
        raise ValidationError("invalid image reference")
    return value


def validate_mem(value):
    if not isinstance(value, str) or not MEM_RE.match(value):
        raise ValidationError("invalid mem_limit (examples: 64m, 256m, 1g)")
    if mem_to_mb(value) <= 0:
        raise ValidationError("mem_limit must be greater than zero")
    return value


def validate_cpus(value):
    if isinstance(value, bool):
        raise ValidationError("invalid cpus value")
    if isinstance(value, (int, float)):
        value = str(value)
    if not isinstance(value, str) or not CPUS_RE.match(value):
        raise ValidationError("invalid cpus (0 < cpus <= 16, max 2 decimals)")
    try:
        parsed = float(value)
    except ValueError:
        raise ValidationError("invalid cpus value")
    if not (0 < parsed <= 16):
        raise ValidationError("cpus must be greater than 0 and at most 16")
    return value


def validate_port(value, name="port"):
    if isinstance(value, bool):
        raise ValidationError("%s must be an integer 1..65535" % name)
    if isinstance(value, int):
        text = str(value)
    elif isinstance(value, str) and PORT_RE.match(value):
        text = value
    else:
        raise ValidationError("%s must be an integer 1..65535" % name)
    if not PORT_RE.match(text):
        raise ValidationError("%s must be an integer 1..65535" % name)
    number = int(text)
    if not (1 <= number <= 65535):
        raise ValidationError("%s must be an integer 1..65535" % name)
    return number


def validate_tier(value):
    value = _require_str(value, "tier")
    if value not in TIERS:
        raise ValidationError("tier must be 'public' or 'private'")
    return value


def validate_db_mode(value):
    value = _require_str(value, "db_mode")
    if value not in DB_MODES:
        raise ValidationError("db_mode must be 'sqlite' or 'postgres'")
    return value


def validate_lines(value, default=50, maximum=500):
    if value is None or value == "":
        return default
    if isinstance(value, bool):
        raise ValidationError("lines must be an integer")
    try:
        number = int(value)
    except (TypeError, ValueError):
        raise ValidationError("lines must be an integer")
    if number < 1 or number > maximum:
        raise ValidationError("lines must be between 1 and %d" % maximum)
    return number


def validate_confirm(body):
    if not isinstance(body, dict):
        raise ValidationError("JSON body must be an object")
    value = body.get("confirm")
    if value is True:
        return True
    if isinstance(value, str) and value.strip().lower() in ("true", "yes", "1"):
        return True
    raise ValidationError(
        "explicit confirmation required: set {\"confirm\": true} for destructive actions"
    )


def mem_to_mb(value):
    text = str(value).strip().lower()
    match = re.match(r"^([0-9]+)([bkmg])?$", text)
    if not match:
        return 0
    number = int(match.group(1))
    unit = match.group(2) or "b"
    if unit == "b":
        return (number + 1048575) // 1048576
    if unit == "k":
        return (number + 1023) // 1024
    if unit == "m":
        return number
    if unit == "g":
        return number * 1024
    return 0


def is_mode_600(path):
    try:
        mode = stat.S_IMODE(os.stat(path).st_mode)
    except OSError:
        return False
    return (mode & 0o077) == 0


def load_env_file(path):
    values = {}
    if not path or not os.path.isfile(path):
        return values
    with open(path, "r", encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, val = line.split("=", 1)
            val = val.strip()
            if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
                val = val[1:-1]
            values[key.strip()] = val
    return values


class ScriptRunner(object):
    """Runs only allowlisted homelab scripts with list args and shell=False."""

    def __init__(self, scripts_dir, use_sudo=True, timeout=30):
        self.scripts_dir = scripts_dir
        self.use_sudo = bool(use_sudo)
        self.timeout = int(timeout)

    def build_command(self, script, args):
        if script not in ALLOWED_SCRIPTS:
            raise ValidationError("script is not allowlisted")
        path = os.path.abspath(os.path.join(self.scripts_dir, script))
        command = [path] + [str(arg) for arg in args]
        if self.use_sudo:
            command = ["sudo", "-n"] + command
        return command

    def run(self, script, args, timeout=None):
        command = self.build_command(script, args)
        effective_timeout = self.timeout if timeout is None else int(timeout)
        try:
            proc = subprocess.run(
                command,
                shell=False,
                capture_output=True,
                text=True,
                timeout=effective_timeout,
                check=False,
            )
        except FileNotFoundError:
            return 127, "", "required script or sudo not found"
        except subprocess.TimeoutExpired:
            return 124, "", "subprocess timed out after %ss" % effective_timeout
        return proc.returncode, proc.stdout or "", proc.stderr or ""
