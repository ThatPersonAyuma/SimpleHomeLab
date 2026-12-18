"""Database helper template for homelab apps (copy/adapt into your app).

Environment contract provided by apps/app-template:
  DB_MODE=sqlite|postgres
  SQLITE_PATH=/data/app.db
  SQLITE_JOURNAL_MODE=WAL
  SQLITE_SYNCHRONOUS=NORMAL
  SQLITE_BUSY_TIMEOUT_MS=5000
  DB_HOST=homelab-postgres, DB_PORT=5432, DB_NAME=app_<name>,
  DB_USER=app_<name>, DB_PASSWORD=<secret> (provisioned by database-admin.sh)

SQLite WAL requires only Python 3 stdlib. PostgreSQL requires the app image to
install a driver (for example psycopg[binary] or psycopg2-binary).
"""

import os
import sqlite3


def db_mode():
    return (os.environ.get("DB_MODE") or "sqlite").strip().lower()


def connect_sqlite(path=None):
    """Open a SQLite connection with WAL, NORMAL sync, and busy timeout."""
    path = path or os.environ.get("SQLITE_PATH", "/data/app.db")
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    timeout_ms = int(os.environ.get("SQLITE_BUSY_TIMEOUT_MS", "5000"))
    conn = sqlite3.connect(path, timeout=timeout_ms / 1000.0)
    mode = os.environ.get("SQLITE_JOURNAL_MODE", "WAL").upper()
    if mode not in ("WAL", "DELETE", "TRUNCATE", "PERSIST", "MEMORY", "OFF"):
        mode = "WAL"
    sync = os.environ.get("SQLITE_SYNCHRONOUS", "NORMAL").upper()
    if sync not in ("OFF", "NORMAL", "FULL", "EXTRA"):
        sync = "NORMAL"
    # PRAGMA values are allowlisted above; journal_mode WAL is persistent.
    conn.execute("PRAGMA journal_mode=%s" % mode)
    conn.execute("PRAGMA synchronous=%s" % sync)
    conn.execute("PRAGMA busy_timeout=%d" % timeout_ms)
    conn.execute("PRAGMA foreign_keys=ON")
    return conn


def postgres_env():
    """Return validated PostgreSQL connection settings from the environment."""
    cfg = {
        "host": os.environ.get("DB_HOST", "homelab-postgres"),
        "port": int(os.environ.get("DB_PORT", "5432")),
        "dbname": os.environ.get("DB_NAME", ""),
        "user": os.environ.get("DB_USER", ""),
        "password": os.environ.get("DB_PASSWORD", ""),
        "sslmode": os.environ.get("DB_SSLMODE", "disable"),
    }
    if not cfg["dbname"] or not cfg["user"] or not cfg["password"]:
        raise RuntimeError(
            "missing PostgreSQL credentials; run database-admin.sh ensure <app>"
        )
    return cfg


def connect_postgres(**overrides):
    """Open PostgreSQL via psycopg 3 (preferred) or psycopg2 if installed."""
    params = postgres_env()
    params.update(overrides)
    try:
        import psycopg  # type: ignore
    except ImportError:
        try:
            import psycopg2  # type: ignore
        except ImportError as exc:
            raise RuntimeError(
                "install psycopg[binary] or psycopg2-binary in the app image"
            ) from exc
        return psycopg2.connect(**params)
    return psycopg.connect(**params)


def connect():
    """Open the configured database mode (SQLite WAL or shared PostgreSQL)."""
    if db_mode() == "postgres":
        return connect_postgres()
    if db_mode() == "sqlite":
        return connect_sqlite()
    raise RuntimeError("unsupported DB_MODE: %s" % db_mode())
