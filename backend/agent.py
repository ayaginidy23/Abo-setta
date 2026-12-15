"""
agent.py - "Ask your data" AI agent (Text-to-SQL), 100% local with Ollama.

Pipeline of one question (every step is streamed to the UI and saved in ai.agent_runs):
    1. Schema RAG      : bge-m3 picks the most relevant gold tables for the question
                         (a small model works better with a short, focused schema)
    2. Memory          : past questions that a user marked 👍 are retrieved as examples
                         (the agent improves with feedback)
    3. SQL writer      : qwen3.5 writes ONE PostgreSQL SELECT as structured JSON {"sql": ...}
    4. Guardrails      : sqlglot parses the SQL -> only SELECT, only gold./ai. tables, LIMIT added
    5. Execution       : read-only transaction + timeout (the database itself refuses writes)
    6. Self-correction : if the SQL fails, the error is sent back to the model (max 3 attempts)
    7. Answer writer   : qwen3.5 explains the result in the language of the question
    8. Chart hint      : a simple rule picks bar / line / table for the frontend

Input : a question in Arabic or English
Output: a stream of events (dicts): step, sql, result, answer, error, done
"""
import json
import time
import urllib.error
import urllib.request
from decimal import Decimal

import numpy as np
import sqlglot
from sqlglot import exp

from db import ENV, execute, query_readonly

OLLAMA_URL = ENV.get("OLLAMA_HOST_URL", "http://localhost:11434")
LLM_MODEL = ENV.get("LLM_MODEL", "qwen3.5:4b")
EMBED_MODEL = ENV.get("EMBED_MODEL", "bge-m3")
ALLOWED_SCHEMAS = {"gold", "ai"}
MAX_ATTEMPTS = 3
TOP_TABLES = 4

# Business description of every table the agent may use (this text is what Schema RAG searches)
TABLE_DOCS = {
    "gold.v_sales_enriched": "Every sales invoice line (cancelled excluded): date, year_month, invoice_number, "
        "branch_name, customer_name, sales_rep_name, sold_as (name typed by cashier), catalog_product_name, "
        "product_source (catalog / ai_matched / unmatched), qty, unit_price, net_amount = revenue, "
        "cost_estimated, gross_profit_estimated. Use for sales, revenue, products sold, customers, best sellers.",
    "gold.kpi_monthly_summary": "One row per month: invoices, revenue, gross profit, purchases, expenses, "
        "profit after expenses. Use for monthly trends, comparing months, total expenses.",
    "gold.kpi_daily_sales": "One row per day: invoices, items sold, revenue, average invoice value. "
        "Use for daily sales, best day, sales on a date.",
    "gold.kpi_customer_rfm": "Customer segmentation RFM: customer_name, last_purchase, recency_days, frequency "
        "(number of invoices), monetary (total spent), rfm_segment (Champions, Loyal, At Risk, Lost...). "
        "Use for best customers, loyal customers, customers at risk, segments.",
    "gold.kpi_product_abc": "Product ranking by revenue with ABC class (A = top 80% of revenue): product_name, "
        "qty_sold, revenue, invoices, abc_class. Use for top products, ABC analysis.",
    "gold.kpi_sales_rep_performance": "Sales representative per month: sales_rep_name, year_month, invoices, "
        "revenue, target, achievement_pct. Use for sales reps, targets.",
    "gold.kpi_inventory_health_ai": "Stock per catalog product: qty_in_system, qty_purchased, qty_sold_ai_matched, "
        "qty_expected, overstated_by. Use for stock, inventory, overstated stock.",
    "gold.kpi_payment_methods": "Customer payments by method (cash, instapay, wallet, card): payments, amount, "
        "pct_of_amount. Use for payment methods.",
    "gold.kpi_supplier_balances": "Suppliers and importers from the ledger: party_type, party_name, opening_balances, "
        "settled, net_cash_effect. Use for suppliers, importers, payments to suppliers.",
    "gold.kpi_process_health": "One row of business process indicators: % manual product lines, % lines without "
        "cost, cancelled invoices, pending approvals, stock movements from sales. Use for problems, data quality.",
    "gold.kpi_ai_product_matching": "How much revenue is linked to the catalog: product_source "
        "(catalog / ai_matched / unmatched), sales_lines, revenue, pct_of_revenue.",
    "gold.fact_expenses": "Each expense: date_key (integer YYYYMMDD), amount, reason, method. Use for expenses details.",
    "gold.fact_purchases": "Each supplier purchase line: date_key (integer YYYYMMDD), purchase_number, "
        "line_product_name, qty, unit_cost, line_total, is_cancelled. Use for purchases.",
}

FEW_SHOT = [
    ("What are the top 5 products by revenue?",
     "SELECT product_name, revenue FROM gold.kpi_product_abc ORDER BY revenue DESC LIMIT 5"),
    ("كام إجمالي المبيعات في كل شهر؟",
     "SELECT year_month, revenue FROM gold.kpi_monthly_summary ORDER BY year_month"),
]

SQL_SCHEMA = {"type": "object", "properties": {"sql": {"type": "string"}}, "required": ["sql"]}


# ----------------------------------------------------------------------------- setup
def ensure_tables():
    """Agent tables: run log (observability) + learned examples (memory)."""
    execute("""
        CREATE SCHEMA IF NOT EXISTS ai;
        CREATE TABLE IF NOT EXISTS ai.agent_runs (
            run_id        BIGSERIAL PRIMARY KEY,
            question      TEXT,
            tables_used   TEXT[],
            final_sql     TEXT,
            attempts      INT,
            status        TEXT,              -- answered | failed
            error         TEXT,
            rows_returned INT,
            answer        TEXT,
            seconds       NUMERIC,
            steps         JSONB,             -- every step with its duration
            feedback      TEXT,              -- up | down (from the user)
            created_at    TIMESTAMPTZ DEFAULT now()
        );
        CREATE TABLE IF NOT EXISTS ai.agent_examples (
            question   TEXT PRIMARY KEY,
            sql        TEXT NOT NULL,
            embedding  REAL[],
            created_at TIMESTAMPTZ DEFAULT now()
        );""")


# ----------------------------------------------------------------------------- ollama
def _post(path: str, payload: dict, timeout: int = 900) -> dict:
    req = urllib.request.Request(OLLAMA_URL + path, data=json.dumps(payload).encode("utf-8"),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def embed(texts: list) -> np.ndarray:
    vectors = np.array(_post("/api/embed", {"model": EMBED_MODEL, "input": texts})["embeddings"],
                       dtype=np.float32)
    return vectors / np.clip(np.linalg.norm(vectors, axis=1, keepdims=True), 1e-9, None)


def chat(messages: list, json_schema: dict = None, max_tokens: int = 300) -> str:
    payload = {"model": LLM_MODEL, "messages": messages, "stream": False, "think": False,
               "options": {"temperature": 0, "num_predict": max_tokens}}
    if json_schema:
        payload["format"] = json_schema
    try:
        answer = _post("/api/chat", payload)
    except urllib.error.HTTPError as e:
        if e.code != 400:
            raise
        payload.pop("think")                 # model / Ollama version without "think" support
        answer = _post("/api/chat", payload)
    return (answer.get("message", {}).get("content") or "").strip()


# ----------------------------------------------------------------------------- steps
_table_vectors = None


def pick_tables(question_vec: np.ndarray) -> list:
    """Schema RAG: cosine similarity between the question and every table description."""
    global _table_vectors
    names = list(TABLE_DOCS)
    if _table_vectors is None:                       # computed once per backend start
        _table_vectors = embed([f"{n}: {TABLE_DOCS[n]}" for n in names])
    scores = _table_vectors @ question_vec
    chosen = [names[i] for i in np.argsort(-scores)[:TOP_TABLES]]
    if "gold.v_sales_enriched" not in chosen:        # the main sales table is always available
        chosen[-1] = "gold.v_sales_enriched"
    return chosen


def describe_tables(tables: list) -> str:
    """Real column names from the database, so the model cannot invent columns."""
    lines = []
    for t in tables:
        schema, name = t.split(".")
        cols = query_readonly(
            "SELECT column_name, data_type FROM information_schema.columns "
            "WHERE table_schema = %s AND table_name = %s ORDER BY ordinal_position", (schema, name))
        col_text = ", ".join(f"{c['column_name']} ({c['data_type']})" for c in cols)
        lines.append(f"TABLE {t}\n  meaning: {TABLE_DOCS[t]}\n  columns: {col_text}")
    return "\n\n".join(lines)


def similar_examples(question_vec: np.ndarray, k: int = 2) -> list:
    """Memory: past 👍 questions closest to this one (falls back to built-in examples)."""
    rows = query_readonly("SELECT question, sql, embedding FROM ai.agent_examples WHERE embedding IS NOT NULL")
    if not rows:
        return FEW_SHOT
    vecs = np.array([r["embedding"] for r in rows], dtype=np.float32)
    vecs /= np.clip(np.linalg.norm(vecs, axis=1, keepdims=True), 1e-9, None)
    best = np.argsort(-(vecs @ question_vec))[:k]
    return [(rows[i]["question"], rows[i]["sql"]) for i in best]


def guard_sql(sql: str) -> str:
    """Guardrails: one read-only SELECT on allowed schemas, always with a LIMIT."""
    sql = sql.strip().rstrip(";")
    try:
        statements = sqlglot.parse(sql, read="postgres")
    except sqlglot.errors.ParseError as e:
        raise ValueError(f"SQL syntax error: {str(e).splitlines()[0]}")
    if len(statements) != 1 or statements[0] is None:
        raise ValueError("Write exactly ONE SQL statement.")
    stmt = statements[0]
    if not isinstance(stmt, exp.Query):
        raise ValueError("Only SELECT queries are allowed.")
    forbidden = (exp.Insert, exp.Update, exp.Delete, exp.Drop, exp.Create, exp.Alter, exp.Command)
    if any(stmt.find(f) for f in forbidden):
        raise ValueError("Only SELECT queries are allowed.")
    cte_names = {c.alias_or_name for c in stmt.find_all(exp.CTE)}
    for table in stmt.find_all(exp.Table):
        if table.name in cte_names and not table.db:
            continue
        if not table.db:
            raise ValueError(f"Use the full table name with its schema, e.g. gold.{table.name}")
        if table.db not in ALLOWED_SCHEMAS:
            raise ValueError(f"Schema '{table.db}' is not allowed. Use only gold.* tables.")
    if not stmt.args.get("limit"):
        sql = f"{sql}\nLIMIT 200"                       # keeps the ORDER BY of the query
    return sql


def chart_hint(columns: list, rows: list) -> dict:
    """Pick a simple chart for the frontend: line for time, bar for categories, else table."""
    if not rows or len(columns) < 2 or len(rows) > 60:
        return {"type": "table"}
    numeric = [c for c in columns if isinstance(rows[0].get(c), (int, float, Decimal))]
    labels = [c for c in columns if c not in numeric]
    if not numeric or not labels:
        return {"type": "table"}
    x = labels[0]
    kind = "line" if x in ("date", "year_month") else "bar"
    return {"type": kind, "x": x, "y": numeric[0]}


def to_jsonable(rows: list) -> list:
    out = []
    for r in rows:
        out.append({k: (float(v) if isinstance(v, Decimal) else
                        v.isoformat() if hasattr(v, "isoformat") else v) for k, v in r.items()})
    return out


# ----------------------------------------------------------------------------- main loop
def run_agent(question: str):
    """Generator: yields events while answering one question. Saves the run in ai.agent_runs."""
    start, steps = time.time(), []
    state = {"tables": [], "sql": None, "attempts": 0, "rows": None, "answer": None, "error": None}

    def step(message: str, **extra):
        steps.append({"t": round(time.time() - start, 1), "message": message, **extra})
        return {"type": "step", "message": message, "t": round(time.time() - start, 1)}

    try:
        yield step("Understanding the question and choosing the relevant tables (bge-m3)…")
        q_vec = embed([question])[0]
        state["tables"] = pick_tables(q_vec)
        yield step("Tables selected: " + ", ".join(state["tables"]), tables=state["tables"])

        examples = similar_examples(q_vec)
        schema_text = describe_tables(state["tables"])
        system = (
            "You are a senior data analyst writing PostgreSQL for a retail shop in Egypt.\n"
            "Rules:\n- Write ONE SELECT query only. Never modify data.\n"
            "- Use ONLY the tables and columns listed below, always with the schema prefix (gold.).\n"
            "- Text values (names) may be Arabic. Use ILIKE '%...%' to search names.\n"
            "- Prefer the kpi_* tables when they already answer the question.\n"
            "- Add ORDER BY and LIMIT 50 when listing rows.\n"
            "Answer as JSON: {\"sql\": \"...\"}\n\n" + schema_text)
        messages = [{"role": "system", "content": system}]
        for q, s in examples:
            messages += [{"role": "user", "content": q},
                         {"role": "assistant", "content": json.dumps({"sql": s})}]
        messages.append({"role": "user", "content": question})

        for attempt in range(1, MAX_ATTEMPTS + 1):
            state["attempts"] = attempt
            yield step(f"Writing SQL (attempt {attempt}/{MAX_ATTEMPTS}) with {LLM_MODEL}…")
            raw = chat(messages, json_schema=SQL_SCHEMA, max_tokens=400)
            try:
                candidate = json.loads(raw).get("sql", "")
            except (ValueError, AttributeError):
                candidate = raw
            try:
                safe_sql = guard_sql(candidate)
                yield {"type": "sql", "sql": safe_sql, "attempt": attempt}
                yield step("Running the query (read-only)…")
                rows = query_readonly(safe_sql)
                state["sql"], state["rows"] = safe_sql, rows
                break
            except Exception as e:                       # guardrail or database error -> self-correct
                error = str(e).splitlines()[0][:300]
                state["error"] = error
                yield step(f"Problem: {error} -> asking the model to fix it", error=error)
                messages += [{"role": "assistant", "content": raw},
                             {"role": "user", "content":
                                 f"That SQL failed with this error: {error}\n"
                                 "Fix it and answer again as JSON {\"sql\": \"...\"}."}]

        if state["rows"] is None:
            raise RuntimeError(f"Could not build a working query after {MAX_ATTEMPTS} attempts: {state['error']}")

        rows = to_jsonable(state["rows"])
        columns = list(rows[0].keys()) if rows else []
        yield {"type": "result", "columns": columns, "rows": rows,
               "chart": chart_hint(columns, state["rows"])}
        state["error"] = None

        yield step("Explaining the result…")
        preview = json.dumps(rows[:20], ensure_ascii=False)
        state["answer"] = chat([
            {"role": "system", "content":
                "You explain query results to a shop manager. Answer in the SAME language as the "
                "question (Egyptian Arabic if the question is Arabic). Be short: 2-4 sentences, "
                "mention the key numbers, do not invent numbers that are not in the data."},
            {"role": "user", "content": f"Question: {question}\nSQL result ({len(rows)} rows, first 20):\n{preview}"},
        ], max_tokens=250) or "Here is the result."
        yield {"type": "answer", "text": state["answer"]}

    except Exception as e:
        state["error"] = str(e)[:500]
        yield {"type": "error", "message": state["error"]}

    finally:
        seconds = round(time.time() - start, 1)
        saved = execute("""
            INSERT INTO ai.agent_runs (question, tables_used, final_sql, attempts, status, error,
                                       rows_returned, answer, seconds, steps)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s) RETURNING run_id""",
            (question, state["tables"], state["sql"], state["attempts"],
             "answered" if state["answer"] else "failed", state["error"],
             len(state["rows"]) if state["rows"] is not None else None,
             state["answer"], seconds, json.dumps(steps, ensure_ascii=False)))
        yield {"type": "done", "run_id": saved[0]["run_id"], "seconds": seconds}


def save_feedback(run_id: int, feedback: str):
    """👍 adds the question + SQL to the agent memory; 👎 is only recorded."""
    rows = execute("UPDATE ai.agent_runs SET feedback = %s WHERE run_id = %s "
                   "RETURNING question, final_sql", (feedback, run_id))
    if feedback == "up" and rows and rows[0]["final_sql"]:
        vec = embed([rows[0]["question"]])[0].tolist()
        execute("""INSERT INTO ai.agent_examples (question, sql, embedding) VALUES (%s, %s, %s)
                   ON CONFLICT (question) DO UPDATE SET sql = EXCLUDED.sql, embedding = EXCLUDED.embedding""",
                (rows[0]["question"], rows[0]["final_sql"], vec))