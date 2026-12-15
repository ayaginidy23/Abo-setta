"""
common.py - shared helpers for the AI scripts (catalog builder, anomalies, forecast).

What it gives:
    read_env()         -> settings from the project .env
    connect()          -> Postgres connection (rows as dicts)
    ollama_ok()        -> is the local Ollama server reachable?
    embed(...)         -> bge-m3 embeddings, cached in ai.embedding_cache (computed once)
    chat_json(...)     -> qwen3.5 answer that follows a JSON schema, cached in ai.llm_cache
                          (same question twice = no second LLM call)
All AI runs locally through Ollama: no data leaves the machine.
"""
import hashlib
import json
import sys
import urllib.error
import urllib.request
from pathlib import Path

import numpy as np
import psycopg
from psycopg.rows import dict_row

PROJECT_DIR = Path(__file__).resolve().parent.parent

SETUP_SQL = """
CREATE SCHEMA IF NOT EXISTS ai;
CREATE TABLE IF NOT EXISTS ai.embedding_cache (
    model TEXT, text_norm TEXT, embedding REAL[], created_at TIMESTAMPTZ DEFAULT now(),
    PRIMARY KEY (model, text_norm));
CREATE TABLE IF NOT EXISTS ai.llm_cache (
    cache_key  TEXT PRIMARY KEY,          -- sha256 of model + messages + schema
    response   TEXT,
    created_at TIMESTAMPTZ DEFAULT now());
"""


def read_env() -> dict:
    env = {}
    for line in (PROJECT_DIR / ".env").read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip()
    return env


ENV = read_env()
OLLAMA_URL = ENV.get("OLLAMA_HOST_URL", "http://localhost:11434")
LLM_MODEL = ENV.get("LLM_MODEL", "qwen3.5:4b")
EMBED_MODEL = ENV.get("EMBED_MODEL", "bge-m3")


def connect():
    conn = psycopg.connect(
        f"host=localhost port={ENV.get('PGPORT', '5432')} dbname={ENV['POSTGRES_DB']} "
        f"user={ENV['POSTGRES_USER']} password={ENV['POSTGRES_PASSWORD']}", row_factory=dict_row)
    conn.execute(SETUP_SQL)
    conn.commit()
    return conn


def _post(path: str, payload: dict, timeout: int = 900) -> dict:
    req = urllib.request.Request(OLLAMA_URL + path, data=json.dumps(payload).encode("utf-8"),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def ollama_ok() -> bool:
    try:
        urllib.request.urlopen(OLLAMA_URL + "/api/tags", timeout=5)
        return True
    except Exception:
        return False


def embed(conn, texts: list, batch: int = 32) -> dict:
    """Return {text: normalized vector}. Cached texts are read from the database, only new ones are computed."""
    texts = list(dict.fromkeys(t for t in texts if t))
    rows = conn.execute("SELECT text_norm, embedding FROM ai.embedding_cache WHERE model = %s AND text_norm = ANY(%s)",
                        (EMBED_MODEL, texts)).fetchall()
    found = {r["text_norm"]: r["embedding"] for r in rows}
    missing = [t for t in texts if t not in found]
    if missing and not ollama_ok():
        print(f"  ! Ollama not reachable: {len(missing)} names without embeddings are skipped")
        missing = []
    for i in range(0, len(missing), batch):
        chunk = missing[i:i + batch]
        vectors = _post("/api/embed", {"model": EMBED_MODEL, "input": chunk})["embeddings"]
        with conn.cursor() as cur:
            cur.executemany("INSERT INTO ai.embedding_cache (model, text_norm, embedding) VALUES (%s, %s, %s) "
                            "ON CONFLICT DO NOTHING", [(EMBED_MODEL, t, v) for t, v in zip(chunk, vectors)])
        conn.commit()
        found.update(zip(chunk, vectors))
    out = {}
    for t, v in found.items():
        v = np.asarray(v, dtype=np.float32)
        out[t] = v / max(np.linalg.norm(v), 1e-9)
    return out


def chat_json(conn, system: str, user: str, schema: dict, max_tokens: int = 300, cache_only: bool = False):
    """Ask qwen3.5 for a JSON answer that follows `schema`. Cached: same prompt -> same answer, no new call.
    cache_only=True: never call the model, only reuse an earlier answer (used when the LLM is off).
    Returns a dict, or None if there is no valid answer."""
    key = hashlib.sha256(json.dumps([LLM_MODEL, system, user, schema], ensure_ascii=False).encode()).hexdigest()
    hit = conn.execute("SELECT response FROM ai.llm_cache WHERE cache_key = %s", (key,)).fetchone()
    if hit:
        content = hit["response"]
    elif cache_only:
        return None
    else:
        payload = {"model": LLM_MODEL, "stream": False, "think": False, "format": schema,
                   "options": {"temperature": 0, "num_predict": max_tokens},
                   "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}]}
        try:
            answer = _post("/api/chat", payload)
        except urllib.error.HTTPError as e:
            if e.code != 400:
                raise
            payload.pop("think")                      # model / Ollama without "think" support
            answer = _post("/api/chat", payload)
        content = (answer.get("message", {}).get("content") or "").strip()
        try:
            json.loads(content)                       # only valid answers are cached
            conn.execute("INSERT INTO ai.llm_cache (cache_key, response) VALUES (%s, %s) ON CONFLICT DO NOTHING",
                         (key, content))
            conn.commit()
        except ValueError:
            pass
    try:
        return json.loads(content)
    except ValueError:
        return None


def robust_z(values) -> np.ndarray:
    """Modified z-score (median / MAD): not fooled by the outliers it is looking for."""
    x = np.asarray(values, dtype=float)
    med = np.median(x)
    mad = np.median(np.abs(x - med))
    if mad == 0:
        mad = np.mean(np.abs(x - med)) or 1.0
    return 0.6745 * (x - med) / mad


def utf8_stdout():
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")