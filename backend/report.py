"""
report.py - AI Executive Report: a management report written by the local LLM from verified facts.

How it works:
    1. collect_facts(): SQL collects the real numbers (sales, profit coverage, AI impact, quality
       problems, anomalies, forecast, missing catalog products, customer segments).
    2. The facts are sent to qwen3.5 with strict rules: use ONLY these numbers, never invent.
    3. The model writes a markdown report (summary, what went well, problems, recommendations)
       in Arabic or English. It is saved in ai.reports, so it opens instantly next time.

Input : gold.*, ai.*, audit.* tables
Output: ai.reports (lang, facts, markdown, seconds)
"""
import json
import time

from agent import chat
from db import execute, query_readonly


def ensure_table():
    execute("""CREATE TABLE IF NOT EXISTS ai.reports (
                   report_id  BIGSERIAL PRIMARY KEY,
                   lang       TEXT,
                   facts      JSONB,
                   content    TEXT,
                   seconds    NUMERIC,
                   created_at TIMESTAMPTZ DEFAULT now())""")


def _safe(sql: str):
    """Optional sections: if a table does not exist yet (AI step not run), skip it."""
    try:
        return query_readonly(sql)
    except Exception:
        return None


def collect_facts() -> dict:
    facts = {
        "period": query_readonly("""SELECT min(date) AS first_day, max(date) AS last_day,
                                           count(DISTINCT invoice_number) AS invoices, round(sum(net_amount)) AS revenue
                                    FROM gold.v_sales_enriched""")[0],
        "last_months": query_readonly("""SELECT year_month, revenue, invoices, expenses, purchases
                                         FROM gold.kpi_monthly_summary ORDER BY year_month DESC LIMIT 3"""),
        "process_problems": query_readonly("SELECT * FROM gold.kpi_process_health")[0],
        "ai_catalog_link": query_readonly("SELECT product_source, pct_of_revenue FROM gold.kpi_ai_product_matching"),
        "top_products": query_readonly("SELECT product_name, round(revenue) AS revenue FROM gold.kpi_product_abc LIMIT 5"),
        "customer_segments": query_readonly("""SELECT rfm_segment, count(*) AS customers FROM gold.kpi_customer_rfm
                                               GROUP BY 1 ORDER BY 2 DESC"""),
        "payment_methods": query_readonly("SELECT method, pct_of_amount FROM gold.kpi_payment_methods"),
        "failed_quality_checks": query_readonly("""
            SELECT check_name, severity, fail_pct FROM audit.dq_results
            WHERE run_id = (SELECT max(run_id) FROM audit.dq_results) AND failed_rows > 0
            ORDER BY CASE severity WHEN 'critical' THEN 1 WHEN 'warning' THEN 2 ELSE 3 END LIMIT 8"""),
        "anomalies": _safe("SELECT kind, entity, event_date, value, expected, severity FROM ai.anomalies "
                           "ORDER BY abs(score) DESC LIMIT 5"),
        "forecast": _safe("""SELECT horizon_days, round(next_total) AS next_total, round(last_period_total) AS last_period_total,
                                    backtest_accuracy FROM ai.forecast_meta ORDER BY created_at DESC LIMIT 1"""),
        "missing_catalog_products": _safe("""SELECT count(*) AS suggestions, round(sum(revenue)) AS revenue_covered
                                             FROM ai.catalog_suggestions"""),
    }
    return json.loads(json.dumps(facts, default=str))          # dates / decimals -> plain JSON


def generate(lang: str) -> dict:
    start = time.time()
    facts = collect_facts()
    language = "Egyptian-friendly Modern Standard Arabic" if lang == "ar" else "English"
    content = chat([
        {"role": "system", "content":
            "You are a senior business analyst writing a one-page executive report for the owner of a retail "
            "shop in Egypt. STRICT RULES: use ONLY the numbers in the facts, never invent numbers or names; "
            "currency is EGP. Write in markdown with exactly these sections (## headings): "
            "Executive summary, What went well, Problems and risks, Recommendations (numbered, practical). "
            f"Write everything in {language}. Keep it under 350 words."},
        {"role": "user", "content": "Facts (JSON):\n" + json.dumps(facts, ensure_ascii=False)},
    ], max_tokens=900)
    seconds = round(time.time() - start, 1)
    saved = execute("INSERT INTO ai.reports (lang, facts, content, seconds) VALUES (%s, %s, %s, %s) "
                    "RETURNING report_id, created_at",
                    (lang, json.dumps(facts, ensure_ascii=False), content, seconds))[0]
    return {"report_id": saved["report_id"], "created_at": str(saved["created_at"]), "lang": lang,
            "content": content, "seconds": seconds}


def latest(lang: str):
    rows = query_readonly("SELECT report_id, lang, content, seconds, created_at FROM ai.reports "
                          "WHERE lang = %s ORDER BY report_id DESC LIMIT 1", (lang,))
    return rows[0] if rows else None