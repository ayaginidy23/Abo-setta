"""
product_matching.py - AI Product Reconciliation (bge-m3 embeddings + qwen3.5 judge, all local).

Problem it solves:
    100% of sales lines are typed by hand (no product id, no cost). So profit cannot be
    calculated and sold items never leave the stock. This script links every hand-typed
    sales name to the most likely catalog product.

How it works:
    1. exact match      : normalized names are identical                -> matched
    2. semantic match   : bge-m3 embeddings + cosine similarity         -> matched if score >= --auto
    3. LLM judge        : gray zone (--min <= score < --auto): qwen3.5 sees the TOP 3 catalog
                          candidates and picks one (or none) with a strict JSON schema answer
                          {match_index, confidence, reason}. Each verdict is saved immediately,
                          so a crash or a stop never loses LLM work, and a re-run reuses it.
                          --time-budget limits the minutes spent on the LLM (laptop friendly).
    4. no match         : score < --min -> "new product" candidate for the catalog
    Human-in-the-loop: every match keeps review_status (pending / approved / rejected),
    which the dashboard can change. Re-running never overwrites a human decision unless
    the suggested product changed.

Input : silver.invoice_lines (hand-typed names), silver.products (catalog)
Output: ai.product_matches (one row per distinct hand-typed name)
        ai.embedding_cache  (embeddings are computed once and reused on the next runs)
Usage :
    python ai/product_matching.py                  (defaults: --auto 0.85 --min 0.65 --time-budget 10)
    python ai/product_matching.py --max-llm 0      (embeddings only, no LLM: fastest)
Needs : pip install "psycopg[binary]" numpy      + Ollama running with bge-m3 and qwen3.5:4b
"""
import argparse
import json
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

import numpy as np
import psycopg

PROJECT_DIR = Path(__file__).resolve().parent.parent

SETUP_SQL = """
CREATE SCHEMA IF NOT EXISTS ai;

CREATE TABLE IF NOT EXISTS ai.embedding_cache (
    model       TEXT,
    text_norm   TEXT,
    embedding   REAL[],
    created_at  TIMESTAMPTZ DEFAULT now(),
    PRIMARY KEY (model, text_norm)
);

CREATE TABLE IF NOT EXISTS ai.product_matches (
    manual_name_norm        TEXT PRIMARY KEY,
    manual_name             TEXT,
    sales_lines             INT,
    revenue                 NUMERIC,
    catalog_product_id      TEXT,
    catalog_product_name    TEXT,
    similarity              NUMERIC,
    second_best_similarity  NUMERIC,
    method                  TEXT,                       -- exact | embedding | embedding+llm
    decision                TEXT,                       -- matched | rejected | needs_review | no_match
    llm_confidence          NUMERIC,
    llm_reason              TEXT,
    review_status           TEXT DEFAULT 'pending',     -- pending | approved | rejected (set by a human)
    matched_at              TIMESTAMPTZ DEFAULT now()
);
"""

JUDGE_SCHEMA = {
    "type": "object",
    "properties": {
        "match_index": {"type": "integer"},     # 1..3 = chosen candidate, 0 = none of them
        "confidence": {"type": "number"},
        "reason": {"type": "string"},
    },
    "required": ["match_index", "confidence", "reason"],
}


# ---------------------------------------------------------------- helpers
def read_env() -> dict:
    env = {}
    for line in (PROJECT_DIR / ".env").read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip()
    return env


def ollama(url: str, path: str, payload: dict, timeout: int = 600) -> dict:
    """POST a JSON payload to the local Ollama server and return the JSON answer."""
    req = urllib.request.Request(url + path, data=json.dumps(payload).encode("utf-8"),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def embed(conn, url: str, model: str, texts: list, batch: int = 32) -> np.ndarray:
    """Return L2-normalized embeddings; reuse ai.embedding_cache, compute only new texts."""
    with conn.cursor() as cur:
        cur.execute("SELECT text_norm, embedding FROM ai.embedding_cache "
                    "WHERE model = %s AND text_norm = ANY(%s)", (model, texts))
        cached = {t: e for t, e in cur.fetchall()}

    missing = [t for t in texts if t not in cached]
    for i in range(0, len(missing), batch):
        chunk = missing[i:i + batch]
        vectors = ollama(url, "/api/embed", {"model": model, "input": chunk})["embeddings"]
        with conn.cursor() as cur:
            cur.executemany(
                "INSERT INTO ai.embedding_cache (model, text_norm, embedding) VALUES (%s, %s, %s) "
                "ON CONFLICT DO NOTHING", [(model, t, v) for t, v in zip(chunk, vectors)])
        conn.commit()
        cached.update(zip(chunk, vectors))
        print(f"    embedded {min(i + batch, len(missing))}/{len(missing)} new texts")

    matrix = np.array([cached[t] for t in texts], dtype=np.float32)
    return matrix / np.clip(np.linalg.norm(matrix, axis=1, keepdims=True), 1e-9, None)


def judge(url: str, model: str, sold_as: str, candidates: list) -> dict:
    """Ask the local LLM which of the candidate catalog products (if any) is the typed product."""
    options = "\n".join(f"{i}. {name}" for i, name in enumerate(candidates, start=1))
    payload = {
        "model": model,
        "stream": False,
        "format": JUDGE_SCHEMA,                     # structured output: the model must follow it
        "options": {"temperature": 0, "num_predict": 120},   # short answer = fast on a laptop CPU
        "think": False,                             # no long hidden reasoning
        "messages": [
            {"role": "system", "content":
                "You match product names for an Egyptian retail shop. Names can be Arabic, "
                "English or mixed, with typos and missing words. Answer only with JSON."},
            {"role": "user", "content":
                f'Name typed by the cashier: "{sold_as}"\n'
                f"Catalog candidates:\n{options}\n"
                "Which candidate is the SAME product? Answer match_index = its number, "
                "or 0 if none is the same product. Also confidence (0 to 1) and a reason of max 10 words."},
        ],
    }
    try:
        answer = ollama(url, "/api/chat", payload)
    except urllib.error.HTTPError as e:
        if e.code != 400:                           # 404 = model not found, etc. -> real error
            raise
        payload.pop("think")                        # 400 = this model/Ollama does not support "think"
        answer = ollama(url, "/api/chat", payload)
    content = (answer.get("message", {}).get("content") or "").strip()
    try:
        verdict = json.loads(content)
        idx = int(verdict.get("match_index", 0))
        return {"match_index": idx if 0 <= idx <= len(candidates) else 0,
                "confidence": verdict.get("confidence"), "reason": str(verdict.get("reason", ""))[:200]}
    except (ValueError, TypeError):                 # empty or broken answer -> a human decides
        return {"match_index": None, "confidence": None, "reason": "LLM gave no valid answer"}


def check_models(url: str, needed: list):
    """Stop early with a clear message if a model name in .env is not installed in Ollama."""
    with urllib.request.urlopen(url + "/api/tags", timeout=30) as resp:
        installed = [m["name"] for m in json.loads(resp.read().decode("utf-8"))["models"]]
    names = set(installed) | {n.removesuffix(":latest") for n in installed}
    missing = [m for m in needed if m not in names]
    if missing:
        sys.exit(f"Model(s) not found in Ollama: {missing}\n"
                 f"Installed models: {installed}\n"
                 "Fix: write the exact name from 'ollama list' in .env (LLM_MODEL / EMBED_MODEL).")


UPSERT_SQL = """
    INSERT INTO ai.product_matches AS m
        (manual_name_norm, manual_name, sales_lines, revenue, catalog_product_id,
         catalog_product_name, similarity, second_best_similarity, method, decision,
         llm_confidence, llm_reason)
    VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
    ON CONFLICT (manual_name_norm) DO UPDATE SET
        manual_name = EXCLUDED.manual_name,
        sales_lines = EXCLUDED.sales_lines,
        revenue = EXCLUDED.revenue,
        review_status = CASE WHEN m.catalog_product_id IS DISTINCT FROM EXCLUDED.catalog_product_id
                             THEN 'pending' ELSE m.review_status END,
        catalog_product_id = EXCLUDED.catalog_product_id,
        catalog_product_name = EXCLUDED.catalog_product_name,
        similarity = EXCLUDED.similarity,
        second_best_similarity = EXCLUDED.second_best_similarity,
        method = EXCLUDED.method,
        decision = EXCLUDED.decision,
        llm_confidence = EXCLUDED.llm_confidence,
        llm_reason = EXCLUDED.llm_reason,
        matched_at = now()"""


def save_rows(conn, rows: list):
    """Insert/update match rows. A human review decision is kept unless the suggestion changed."""
    with conn.cursor() as cur:
        cur.executemany(UPSERT_SQL, rows)
    conn.commit()


# ---------------------------------------------------------------- main
def main():
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    ap = argparse.ArgumentParser(description="AI product reconciliation")
    ap.add_argument("--auto", type=float, default=0.85, help="similarity >= this -> matched without LLM")
    ap.add_argument("--min", type=float, default=0.65, help="similarity < this -> no match")
    ap.add_argument("--max-llm", type=int, default=200, help="max gray-zone names sent to the LLM")
    ap.add_argument("--time-budget", type=float, default=10, help="max minutes spent on LLM calls")
    ap.add_argument("--ollama-url", default="http://localhost:11434")
    args = ap.parse_args()

    env = read_env()
    embed_model = env.get("EMBED_MODEL", "bge-m3")
    llm_model = env.get("LLM_MODEL", "qwen3.5:4b")
    conninfo = (f"host=localhost port={env.get('PGPORT', '5432')} dbname={env['POSTGRES_DB']} "
                f"user={env['POSTGRES_USER']} password={env['POSTGRES_PASSWORD']}")

    check_models(args.ollama_url, [embed_model] + ([llm_model] if args.max_llm > 0 else []))
    print(f"Models: embeddings = {embed_model} | judge = {llm_model if args.max_llm > 0 else 'off'}")

    with psycopg.connect(conninfo) as conn:
        conn.execute(SETUP_SQL)
        conn.commit()

        manual = conn.execute("""
            SELECT product_name_norm, min(product_name), count(*), COALESCE(sum(line_total), 0)
            FROM silver.invoice_lines
            WHERE product_id IS NULL AND product_name_norm IS NOT NULL
            GROUP BY product_name_norm
            ORDER BY sum(line_total) DESC NULLS LAST""").fetchall()
        catalog = conn.execute("""
            SELECT product_id, product_name, product_name_norm
            FROM silver.products WHERE product_name_norm IS NOT NULL""").fetchall()
        print(f"Hand-typed names: {len(manual)} | catalog products: {len(catalog)}")
        if not manual or not catalog:
            print("Nothing to match.")
            return

        # 1) embeddings (cached)
        t0 = time.time()
        print(f"Embedding with {embed_model} ...")
        cat_vec = embed(conn, args.ollama_url, embed_model, [c[2] for c in catalog])
        man_vec = embed(conn, args.ollama_url, embed_model, [m[0] for m in manual])
        print(f"  done in {time.time() - t0:.1f}s")

        # 2) cosine similarity: every hand-typed name against every catalog product
        sims = man_vec @ cat_vec.T
        catalog_by_norm = {c[2]: c for c in catalog}

        # Earlier LLM verdicts are reused (no repeated LLM calls for the same name)
        previous = {r[0]: r[1:] for r in conn.execute(
            "SELECT manual_name_norm, catalog_product_id, catalog_product_name, decision, "
            "llm_confidence, llm_reason FROM ai.product_matches "
            "WHERE method = 'embedding+llm' AND decision <> 'needs_review'").fetchall()}
        llm_deadline = time.time() + args.time_budget * 60

        rows, llm_calls, reused = [], 0, 0
        for i, (norm, name, lines, revenue) in enumerate(manual):
            order = np.argsort(-sims[i])
            best, second = order[0], (order[1] if len(order) > 1 else order[0])
            score, score2 = float(sims[i][best]), float(sims[i][second])
            pid, pname, _ = catalog[best]
            conf, reason = None, None

            if norm in catalog_by_norm:                                  # exact
                pid, pname, _ = catalog_by_norm[norm]
                method, decision, score = "exact", "matched", 1.0
            elif score >= args.auto:                                     # confident embedding
                method, decision = "embedding", "matched"
            elif score >= args.min and norm in previous:                 # judged in an earlier run
                pid, pname, decision, conf, reason = previous[norm]
                method = "embedding+llm"
                reused += 1
            elif (score >= args.min and llm_calls < args.max_llm
                  and time.time() < llm_deadline):                       # gray zone -> LLM judge
                llm_calls += 1
                top3 = [catalog[j] for j in order[:3]]
                verdict = judge(args.ollama_url, llm_model, name, [c[1] for c in top3])
                conf, reason, method = verdict["confidence"], verdict["reason"], "embedding+llm"
                if verdict["match_index"] is None:                       # no valid answer
                    decision = "needs_review"
                elif verdict["match_index"] == 0:                        # none of the 3
                    decision, pid, pname = "rejected", None, None
                else:                                                    # picked one of the 3
                    chosen = top3[verdict["match_index"] - 1]
                    pid, pname = chosen[0], chosen[1]
                    score = float(sims[i][order[verdict["match_index"] - 1]])
                    decision = "matched"
                save_rows(conn, [(norm, name, lines, revenue, pid, pname, round(score, 4),
                                  round(score2, 4), method, decision, conf, reason)])  # saved now
                left = max(0, llm_deadline - time.time()) / 60
                print(f"    LLM {llm_calls:>3}: '{name}' -> {pname or 'none'} ({decision})"
                      f"  [{left:.1f} min left]")
            elif score >= args.min:                                      # gray zone, budget used
                method, decision = "embedding", "needs_review"
            else:                                                        # nothing close
                method, decision, pid, pname = "embedding", "no_match", None, None

            rows.append((norm, name, lines, revenue, pid, pname, round(score, 4),
                         round(score2, 4), method, decision, conf, reason))

        # 3) save everything (LLM rows were already saved one by one)
        save_rows(conn, rows)

        # 4) summary
        print(f"\nLLM calls this run: {llm_calls} | earlier LLM verdicts reused: {reused}")
        print("Result by decision:")
        for d, n, rev in conn.execute("""
                SELECT decision, count(*), round(100.0 * sum(revenue) / NULLIF(sum(sum(revenue)) OVER (), 0), 1)
                FROM ai.product_matches GROUP BY decision ORDER BY 2 DESC""").fetchall():
            print(f"  {d:<13} {n:>5} names   {rev}% of hand-typed revenue")
        hist = np.histogram([r[6] for r in rows], bins=[0, .5, .65, .75, .85, .95, 1.01])[0]
        print("\nSimilarity distribution (use it to tune --auto / --min):")
        for label, n in zip(["<0.50", "0.50-0.65", "0.65-0.75", "0.75-0.85", "0.85-0.95", ">=0.95"], hist):
            print(f"  {label:<10} {n}")


if __name__ == "__main__":
    main()