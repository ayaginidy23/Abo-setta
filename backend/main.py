"""
main.py - FastAPI backend: the single door between the React dashboard and the data.

Run   : uvicorn main:app --reload --port 8000      (from the backend folder)
Docs  : http://localhost:8000/docs  (interactive API, generated automatically)

Endpoints
    GET  /api/health                 -> is the database reachable?
    GET  /api/overview               -> headline numbers for the home page
    GET  /api/kpi/{name}             -> any KPI view (whitelisted names only)
    GET  /api/quality                -> latest data quality results + history per run
    GET  /api/pipeline/runs          -> last pipeline steps (automation log)
    GET  /api/matches                -> AI product matches (filter by decision)
    POST /api/matches/review         -> human approves / rejects a match (human-in-the-loop)
    POST /api/chat                   -> AI agent answer, streamed step by step (Server-Sent Events)
    POST /api/chat/{run_id}/feedback -> 👍 / 👎 on an answer (👍 teaches the agent)
    GET  /api/agent/runs             -> agent history: question, SQL, attempts, time (observability)
    GET  /api/notifications          -> alerts built from live data (quality, AI, anomalies, forecast)
    GET  /api/catalog                -> AI Catalog Builder suggestions (missing products)
    POST /api/catalog/review         -> human accepts / rejects a suggestion
    GET  /api/anomalies              -> unusual days, prices and expenses + AI explanations
    GET  /api/forecast               -> daily history + 30-day forecast + backtest accuracy
    GET  /api/report?lang=ar         -> latest AI executive report
    POST /api/report?lang=ar         -> generate a new AI executive report (1-3 minutes on a laptop)
"""
import json

from fastapi import FastAPI, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import StreamingResponse
from pydantic import BaseModel

import agent
import report
from db import execute, query_readonly

app = FastAPI(title="project5 API", version="1.0")

# The React dev server runs on another port, so the browser needs CORS permission
app.add_middleware(CORSMiddleware, allow_origins=["http://localhost:5173", "http://127.0.0.1:5173"],
                   allow_methods=["*"], allow_headers=["*"])

# Only these views can be requested by name (no SQL injection through the URL)
KPI_VIEWS = {
    "monthly": "gold.kpi_monthly_summary",
    "daily": "gold.kpi_daily_sales",
    "products": "gold.kpi_product_abc",
    "customers": "gold.kpi_customer_rfm",
    "reps": "gold.kpi_sales_rep_performance",
    "inventory": "gold.kpi_inventory_health_ai",
    "payments": "gold.kpi_payment_methods",
    "suppliers": "gold.kpi_supplier_balances",
    "matching": "gold.kpi_ai_product_matching",
    "process": "gold.kpi_process_health",
}


@app.on_event("startup")
def startup():
    agent.ensure_tables()
    report.ensure_table()


def safe(sql: str, params=None):
    """For tables created by optional AI steps: empty result instead of an error if they do not exist yet."""
    try:
        return query_readonly(sql, params)
    except Exception:
        return []


@app.get("/api/health")
def health():
    return {"database": query_readonly("SELECT now() AS server_time")[0]}


@app.get("/api/overview")
def overview():
    totals = query_readonly("""
        SELECT count(DISTINCT invoice_number) AS invoices, sum(net_amount) AS revenue,
               sum(qty) AS items_sold, min(date) AS first_date, max(date) AS last_date
        FROM gold.v_sales_enriched""")[0]
    return {
        "totals": totals,
        "process": query_readonly("SELECT * FROM gold.kpi_process_health")[0],
        "matching": query_readonly("SELECT * FROM gold.kpi_ai_product_matching"),
        "monthly": query_readonly("SELECT * FROM gold.kpi_monthly_summary"),
        "segments": query_readonly("""SELECT rfm_segment, count(*) AS customers, sum(monetary) AS revenue
                                      FROM gold.kpi_customer_rfm GROUP BY 1 ORDER BY 3 DESC"""),
    }


@app.get("/api/kpi/{name}")
def kpi(name: str, limit: int = 500):
    if name not in KPI_VIEWS:
        raise HTTPException(404, f"Unknown KPI. Available: {list(KPI_VIEWS)}")
    return query_readonly(f"SELECT * FROM {KPI_VIEWS[name]} LIMIT %s", (min(limit, 5000),))


@app.get("/api/quality")
def quality():
    latest = query_readonly("""
        SELECT check_name, table_name, severity, failed_rows, total_rows, fail_pct, description
        FROM audit.dq_results WHERE run_id = (SELECT max(run_id) FROM audit.dq_results)
        ORDER BY CASE severity WHEN 'critical' THEN 1 WHEN 'warning' THEN 2 ELSE 3 END, fail_pct DESC""")
    history = query_readonly("""
        SELECT run_id, count(*) FILTER (WHERE failed_rows > 0) AS failing_checks, count(*) AS checks
        FROM audit.dq_results GROUP BY run_id ORDER BY run_id DESC LIMIT 20""")
    quarantine = query_readonly("""SELECT table_name, reason, count(*) AS rows FROM audit.quarantine
                                   GROUP BY 1, 2 ORDER BY 3 DESC""")
    return {"latest": latest, "history": history, "quarantine": quarantine}


@app.get("/api/pipeline/runs")
def pipeline_runs():
    return query_readonly("SELECT * FROM audit.pipeline_runs ORDER BY logged_at DESC LIMIT 60")


@app.get("/api/matches")
def matches(decision: str = None, limit: int = 300):
    summary = query_readonly("""SELECT decision, count(*) AS names, sum(revenue) AS revenue
                                FROM ai.product_matches GROUP BY 1 ORDER BY 3 DESC""")
    rows = query_readonly("""
        SELECT manual_name_norm, manual_name, sales_lines, revenue, catalog_product_id,
               catalog_product_name, similarity, method, decision, llm_confidence, llm_reason, review_status
        FROM ai.product_matches
        WHERE (%(d)s::text IS NULL OR decision = %(d)s)
        ORDER BY revenue DESC NULLS LAST LIMIT %(l)s""", {"d": decision, "l": min(limit, 2000)})
    return {"summary": summary, "rows": rows}


class Review(BaseModel):
    manual_name_norm: str
    review_status: str                     # approved | rejected | pending


@app.post("/api/matches/review")
def review(body: Review):
    if body.review_status not in ("approved", "rejected", "pending"):
        raise HTTPException(400, "review_status must be approved, rejected or pending")
    rows = execute("UPDATE ai.product_matches SET review_status = %s WHERE manual_name_norm = %s "
                   "RETURNING manual_name_norm, review_status", (body.review_status, body.manual_name_norm))
    if not rows:
        raise HTTPException(404, "Match not found")
    return rows[0]                          # gold views use ai.v_accepted_matches -> effect is immediate


class Question(BaseModel):
    question: str


@app.post("/api/chat")
def chat(body: Question):
    """Server-Sent Events: each agent step is sent as soon as it happens."""
    def events():
        for event in agent.run_agent(body.question.strip()):
            yield f"data: {json.dumps(event, ensure_ascii=False, default=str)}\n\n"
    return StreamingResponse(events(), media_type="text/event-stream")


class Feedback(BaseModel):
    feedback: str                           # up | down


@app.post("/api/chat/{run_id}/feedback")
def feedback(run_id: int, body: Feedback):
    if body.feedback not in ("up", "down"):
        raise HTTPException(400, "feedback must be up or down")
    agent.save_feedback(run_id, body.feedback)
    return {"run_id": run_id, "feedback": body.feedback}


@app.get("/api/agent/runs")
def agent_runs(limit: int = 50):
    return query_readonly("""SELECT run_id, question, tables_used, final_sql, attempts, status, error,
                                    rows_returned, seconds, feedback, created_at
                             FROM ai.agent_runs ORDER BY run_id DESC LIMIT %s""", (min(limit, 500),))


@app.get("/api/notifications")
def notifications():
    """Alerts built from the live data. Each item has a code + numbers; the UI translates the text."""
    items = []
    p = query_readonly("SELECT * FROM gold.kpi_process_health")[0]
    if (p["pct_lines_without_cost"] or 0) > 0:
        items.append({"level": "critical", "code": "no_cost", "value": p["pct_lines_without_cost"]})
    if (p["stock_movements_from_sales"] or 0) == 0:
        items.append({"level": "critical", "code": "stock_not_deducted"})
    if (p["pct_lines_manual_product"] or 0) > 0:
        items.append({"level": "warning", "code": "manual_products", "value": p["pct_lines_manual_product"]})
    if p["pending_approvals"]:
        items.append({"level": "warning", "code": "pending_approvals", "value": p["pending_approvals"]})
    review = query_readonly("SELECT count(*) AS n FROM ai.product_matches "
                            "WHERE decision = 'needs_review' AND review_status = 'pending'")[0]["n"]
    if review:
        items.append({"level": "warning", "code": "matches_to_review", "value": review})
    for c in query_readonly("""SELECT check_name, fail_pct FROM audit.dq_results
                               WHERE run_id = (SELECT max(run_id) FROM audit.dq_results)
                                 AND severity = 'critical' AND failed_rows > 0"""):
        items.append({"level": "critical", "code": "dq_failed", "check": c["check_name"], "value": c["fail_pct"]})
    linked = query_readonly("""SELECT COALESCE(sum(pct_of_revenue) FILTER (WHERE product_source <> 'unmatched'), 0) AS pct
                               FROM gold.kpi_ai_product_matching""")[0]["pct"]
    items.append({"level": "success", "code": "ai_linked", "value": linked})
    last = query_readonly("SELECT run_id, bool_and(status = 'ok') AS ok FROM audit.pipeline_runs "
                          "GROUP BY run_id ORDER BY run_id DESC LIMIT 1")
    for a in safe("""SELECT summary_ar, summary_en, explanation_ar, explanation_en FROM ai.anomalies
                     WHERE severity = 'high' ORDER BY abs(score) DESC LIMIT 3"""):
        items.append({"level": "warning", "code": "anomaly",
                      "text_ar": a["explanation_ar"] or a["summary_ar"], "text_en": a["explanation_en"] or a["summary_en"]})
    cat = safe("SELECT count(*) AS n, sum(revenue) AS revenue FROM ai.catalog_suggestions WHERE status = 'pending'")
    if cat and cat[0]["n"]:
        items.append({"level": "info", "code": "catalog_suggestions", "value": cat[0]["n"], "revenue": cat[0]["revenue"]})
    fc = safe("SELECT horizon_days, next_total FROM ai.forecast_meta ORDER BY created_at DESC LIMIT 1")
    if fc:
        items.append({"level": "info", "code": "forecast", "value": fc[0]["next_total"], "days": fc[0]["horizon_days"]})
    if last:
        items.append({"level": "info" if last[0]["ok"] else "critical", "code": "pipeline_run",
                      "when": last[0]["run_id"], "ok": last[0]["ok"]})
    return items


@app.get("/api/catalog")
def catalog():
    return safe("""SELECT group_id, suggested_name, category, named_by, llm_confidence, members, member_count,
                          sales_lines, revenue, typical_price, status
                   FROM ai.catalog_suggestions ORDER BY revenue DESC""")


class CatalogReview(BaseModel):
    group_id: str
    status: str                             # accepted | rejected | pending


@app.post("/api/catalog/review")
def catalog_review(body: CatalogReview):
    if body.status not in ("accepted", "rejected", "pending"):
        raise HTTPException(400, "status must be accepted, rejected or pending")
    rows = execute("UPDATE ai.catalog_suggestions SET status = %s WHERE group_id = %s RETURNING group_id, status",
                   (body.status, body.group_id))
    if not rows:
        raise HTTPException(404, "Suggestion not found")
    return rows[0]


@app.get("/api/anomalies")
def anomalies():
    return safe("""SELECT anomaly_id, kind, entity, event_date, value, expected, score, severity, context,
                          summary_ar, summary_en, explanation_ar, explanation_en
                   FROM ai.anomalies ORDER BY abs(score) DESC""")


@app.get("/api/forecast")
def forecast(history_days: int = 90):
    meta = safe("SELECT * FROM ai.forecast_meta ORDER BY created_at DESC LIMIT 1")
    series = safe("""SELECT date, actual, forecast, lower, upper FROM ai.forecast_daily
                     WHERE date > (SELECT max(date) FROM ai.forecast_daily WHERE actual IS NOT NULL) - %s
                     ORDER BY date""", (history_days,))
    return {"meta": meta[0] if meta else None, "series": series}


@app.get("/api/report")
def get_report(lang: str = "en"):
    return report.latest("ar" if lang == "ar" else "en")


@app.post("/api/report")
def new_report(lang: str = "en"):
    return report.generate("ar" if lang == "ar" else "en")