"""
anomaly_detection.py - finds unusual numbers and lets the AI explain them (Arabic + English).

What is checked (statistics, no AI needed):
    1. daily_sales   : days whose revenue is far from a normal day
    2. price         : a product sold at a price far from its usual price (typing errors, wrong discounts)
    3. expense       : expenses much bigger than usual
    Method: modified z-score with median and MAD -> robust: the outliers do not hide themselves.
            |score| > 3.5 = anomaly, > 6 = high severity.

What the AI adds (qwen3.5, optional):
    For the most important anomalies, the model gets the facts (numbers + context such as the
    biggest invoices of that day) and writes a short explanation + what to check, in Arabic and English.
    Every anomaly always has a plain template explanation too, so the page works without the LLM.
    With --no-llm, explanations written in an earlier run are reused from the cache.

Input : gold.kpi_daily_sales, gold.v_sales_enriched, gold.fact_expenses
Output: ai.anomalies (rebuilt every run)
Usage : python ai/anomaly_detection.py [--threshold 3.5] [--explain 10] [--no-llm]
"""
import argparse
import json
import time

import numpy as np

from common import chat_json, connect, robust_z, utf8_stdout

EXPLAIN_SCHEMA = {
    "type": "object",
    "properties": {"explanation_ar": {"type": "string"}, "explanation_en": {"type": "string"}},
    "required": ["explanation_ar", "explanation_en"],
}

SETUP = """
DROP TABLE IF EXISTS ai.anomalies;
CREATE TABLE ai.anomalies (
    anomaly_id     SERIAL PRIMARY KEY,
    kind           TEXT,         -- daily_sales | price | expense
    entity         TEXT,         -- the day, the product name or the expense reason
    event_date     DATE,
    value          NUMERIC,      -- what happened
    expected       NUMERIC,      -- what is normal (median)
    score          NUMERIC,      -- robust z-score
    severity       TEXT,         -- high | medium
    context        JSONB,        -- facts given to the AI
    summary_ar     TEXT,         -- template text (always present)
    summary_en     TEXT,
    explanation_ar TEXT,         -- AI explanation (when the LLM ran)
    explanation_en TEXT,
    created_at     TIMESTAMPTZ DEFAULT now()
);
"""


def pct(value, expected):
    return round(100 * (value - expected) / expected) if expected else 0


def find_daily(conn, threshold):
    days = conn.execute("SELECT date, revenue, invoices FROM gold.kpi_daily_sales ORDER BY date").fetchall()
    if len(days) < 14:
        return []
    z = robust_z([float(d["revenue"]) for d in days])
    median = float(np.median([float(d["revenue"]) for d in days]))
    out = []
    for d, s in zip(days, z):
        if abs(s) <= threshold:
            continue
        top = conn.execute("""SELECT invoice_number, customer_name, sum(net_amount) AS amount
                              FROM gold.v_sales_enriched WHERE date = %s
                              GROUP BY 1, 2 ORDER BY 3 DESC LIMIT 3""", (d["date"],)).fetchall()
        v, p = float(d["revenue"]), pct(float(d["revenue"]), median)
        word_en, word_ar = ("higher", "أعلى") if v > median else ("lower", "أقل")
        out.append(dict(kind="daily_sales", entity=str(d["date"]), event_date=d["date"], value=v, expected=median,
                        score=float(s), context={"invoices_that_day": d["invoices"],
                                                 "biggest_invoices": [dict(r, amount=float(r["amount"])) for r in top]},
                        summary_en=f"Sales on {d['date']} were {v:,.0f} EGP, {abs(p)}% {word_en} than a normal day ({median:,.0f}).",
                        summary_ar=f"مبيعات يوم {d['date']} كانت {v:,.0f} ج.م، {word_ar} من اليوم العادي ({median:,.0f}) بنسبة {abs(p)}%."))
    return out


def find_prices(conn, threshold):
    rows = conn.execute("""SELECT sold_as, date, invoice_number, unit_price
                           FROM gold.v_sales_enriched WHERE unit_price > 0""").fetchall()
    by_product = {}
    for r in rows:
        by_product.setdefault(r["sold_as"], []).append(r)
    out = []
    for name, lines in by_product.items():
        if len(lines) < 5:
            continue
        prices = [float(l["unit_price"]) for l in lines]
        median = float(np.median(prices))
        for l, s in zip(lines, robust_z(prices)):
            ratio = float(l["unit_price"]) / median if median else 1
            if abs(s) > threshold and (ratio > 2 or ratio < 0.5):
                v = float(l["unit_price"])
                out.append(dict(kind="price", entity=name, event_date=l["date"], value=v, expected=median,
                                score=float(s), context={"invoice": l["invoice_number"], "times_sold": len(lines)},
                                summary_en=f"'{name}' sold at {v:,.2f} EGP on invoice {l['invoice_number']}; usual price is {median:,.2f}.",
                                summary_ar=f"'{name}' اتباع بسعر {v:,.2f} ج.م في فاتورة {l['invoice_number']}، والسعر المعتاد {median:,.2f}."))
    return out


def find_expenses(conn, threshold):
    rows = conn.execute("""SELECT d.date, e.amount, e.reason FROM gold.fact_expenses e
                           JOIN gold.dim_date d USING (date_key)""").fetchall()
    if len(rows) < 8:
        return []
    amounts = [float(r["amount"]) for r in rows]
    median = float(np.median(amounts))
    out = []
    for r, s in zip(rows, robust_z(amounts)):
        if s > threshold:
            v = float(r["amount"])
            out.append(dict(kind="expense", entity=r["reason"] or "-", event_date=r["date"], value=v, expected=median,
                            score=float(s), context={"reason": r["reason"]},
                            summary_en=f"Expense of {v:,.0f} EGP on {r['date']} ({r['reason']}); a usual expense is {median:,.0f}.",
                            summary_ar=f"مصروف {v:,.0f} ج.م يوم {r['date']} ({r['reason']})، والمصروف المعتاد {median:,.0f}."))
    return out


def main():
    utf8_stdout()
    ap = argparse.ArgumentParser(description="Anomaly detection with AI explanations")
    ap.add_argument("--threshold", type=float, default=3.5)
    ap.add_argument("--explain", type=int, default=10, help="how many top anomalies the LLM explains")
    ap.add_argument("--time-budget", type=float, default=5, help="max minutes spent on LLM calls")
    ap.add_argument("--no-llm", action="store_true")
    args = ap.parse_args()

    with connect() as conn:
        conn.execute(SETUP)
        conn.commit()
        found = find_daily(conn, args.threshold) + find_prices(conn, args.threshold) + find_expenses(conn, args.threshold)
        found.sort(key=lambda a: -abs(a["score"]))
        found = found[:50]
        print(f"Anomalies found: {len(found)}")

        deadline = time.time() + args.time_budget * 60
        for i, a in enumerate(found):
            a["severity"] = "high" if abs(a["score"]) > 6 else "medium"
            a["explanation_ar"] = a["explanation_en"] = None
            use_llm = not args.no_llm and time.time() < deadline
            if i < args.explain:
                facts = {k: a[k] for k in ("kind", "entity", "value", "expected")}
                facts["event_date"], facts["context"] = str(a["event_date"]), a["context"]
                answer = chat_json(conn,
                    "You are a retail business analyst in Egypt. Explain an unusual number to the shop manager. "
                    "Use ONLY the facts given, never invent numbers. 2 short sentences: what happened and what "
                    "to check. Answer only with JSON.",
                    "Facts: " + json.dumps(facts, ensure_ascii=False, default=str) +
                    "\nWrite explanation_ar in Egyptian Arabic and explanation_en in English.",
                    EXPLAIN_SCHEMA, max_tokens=250, cache_only=not use_llm)
                if answer:
                    a["explanation_ar"], a["explanation_en"] = answer.get("explanation_ar"), answer.get("explanation_en")
                if use_llm:
                    print(f"    explained {i + 1}: {a['kind']} {a['entity']}")

        with conn.cursor() as cur:
            cur.executemany("""
                INSERT INTO ai.anomalies (kind, entity, event_date, value, expected, score, severity, context,
                                          summary_ar, summary_en, explanation_ar, explanation_en)
                VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)""",
                [(a["kind"], a["entity"], a["event_date"], a["value"], a["expected"], round(a["score"], 2),
                  a["severity"], json.dumps(a["context"], ensure_ascii=False, default=str), a["summary_ar"],
                  a["summary_en"], a["explanation_ar"], a["explanation_en"]) for a in found])
        conn.commit()
        for k in ("daily_sales", "price", "expense"):
            print(f"  {k:<12} {sum(1 for a in found if a['kind'] == k)}")


if __name__ == "__main__":
    main()