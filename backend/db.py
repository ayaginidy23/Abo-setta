"""
db.py - Postgres access for the backend.

Input : connection settings from the project .env
Output: helper functions that return rows as dictionaries
Safety: query_readonly() runs inside a READ ONLY transaction with a time limit,
        so even a bad SQL from the AI agent can never change or lock the data.
"""
import os
from pathlib import Path

import psycopg
from psycopg.rows import dict_row

PROJECT_DIR = Path(__file__).resolve().parent.parent


def read_env() -> dict:
    env = {}
    path = PROJECT_DIR / ".env"
    if path.exists():
        for line in path.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                env[k.strip()] = v.strip()
    env.update({k: v for k, v in os.environ.items() if k.startswith(("POSTGRES_", "PG", "OLLAMA", "LLM_", "EMBED_"))})
    return env


ENV = read_env()
CONNINFO = (f"host={ENV.get('PGHOST', 'localhost')} port={ENV.get('PGPORT', '5432')} "
            f"dbname={ENV['POSTGRES_DB']} user={ENV['POSTGRES_USER']} password={ENV['POSTGRES_PASSWORD']}")


def query_readonly(sql: str, params=None, timeout_ms: int = 15000) -> list:
    """Run a SELECT safely: read-only transaction + statement timeout. Returns a list of dicts."""
    with psycopg.connect(CONNINFO, row_factory=dict_row) as conn:
        conn.execute("SET TRANSACTION READ ONLY")
        conn.execute(f"SET LOCAL statement_timeout = {int(timeout_ms)}")
        rows = conn.execute(sql, params).fetchall()
        conn.rollback()
        return rows


def execute(sql: str, params=None) -> list:
    """Run a write statement (used only by our own code, never by the AI). Returns rows if any."""
    with psycopg.connect(CONNINFO, row_factory=dict_row) as conn:
        cur = conn.execute(sql, params)
        rows = cur.fetchall() if cur.description else []
        conn.commit()
        return rows