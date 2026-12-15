"""
catalog_builder.py - AI Catalog Builder: proposes the products that are MISSING from the catalog.

Problem it solves:
    After product matching, many hand-typed names still have no catalog product (no_match / rejected).
    They are real products that are sold every day but do not exist in the catalog.

How it works:
    1. Take every unmatched hand-typed name (+ its sales and revenue).
    2. Group names that mean the same product with bge-m3 embeddings
       (greedy clustering: a name joins a group if it is similar enough to the group's center).
    3. qwen3.5 reads each group and proposes ONE clean product name + a category (strict JSON).
       Without the LLM (--no-llm) earlier AI names are reused from the cache; new groups get the
       best-selling spelling.
    4. Typical selling price (median) and revenue covered are calculated for each suggestion.
    A human accepts or rejects each suggestion in the dashboard (status is kept across runs).

Input : ai.product_matches (decision no_match / rejected), silver.invoice_lines
Output: ai.catalog_suggestions (one row per proposed new catalog product)
Usage : python ai/catalog_builder.py [--threshold 0.82] [--time-budget 5] [--no-llm]
"""
import argparse
import hashlib
import time

import numpy as np

from common import chat_json, connect, embed, utf8_stdout

NAME_SCHEMA = {
    "type": "object",
    "properties": {"product_name": {"type": "string"}, "category": {"type": "string"},
                   "confidence": {"type": "number"}},
    "required": ["product_name", "category", "confidence"],
}

SETUP = """
CREATE TABLE IF NOT EXISTS ai.catalog_suggestions (
    group_id        TEXT PRIMARY KEY,          -- stable id from the member names (keeps human status)
    suggested_name  TEXT,
    category        TEXT,
    named_by        TEXT,                      -- llm | top_spelling
    llm_confidence  NUMERIC,
    members         TEXT[],                    -- hand-typed spellings in this group
    member_count    INT,
    sales_lines     INT,
    revenue         NUMERIC,
    typical_price   NUMERIC,                   -- median unit price seen in sales
    status          TEXT DEFAULT 'pending',    -- pending | accepted | rejected (human decision)
    created_at      TIMESTAMPTZ DEFAULT now()
);
"""


def cluster(names: list, vectors: dict, threshold: float) -> list:
    """Greedy clustering. Names are processed by revenue (biggest first); each one joins the most
    similar existing group if similarity >= threshold, otherwise it starts a new group."""
    groups, centers = [], []
    for n in names:
        v = vectors.get(n["norm"])
        if v is None:
            continue
        if centers:
            sims = np.array(centers) @ v
            best = int(np.argmax(sims))
            if sims[best] >= threshold:
                groups[best].append(n)
                c = np.sum([vectors[m["norm"]] for m in groups[best]], axis=0)
                centers[best] = c / np.linalg.norm(c)
                continue
        groups.append([n])
        centers.append(v)
    return groups


def main():
    utf8_stdout()
    ap = argparse.ArgumentParser(description="AI Catalog Builder")
    ap.add_argument("--threshold", type=float, default=0.82, help="similarity needed to join a group")
    ap.add_argument("--time-budget", type=float, default=5, help="max minutes spent on LLM naming")
    ap.add_argument("--no-llm", action="store_true", help="name groups by their best-selling spelling")
    args = ap.parse_args()

    with connect() as conn:
        conn.execute(SETUP)
        conn.commit()
        names = conn.execute("""
            SELECT manual_name_norm AS norm, manual_name AS name, sales_lines, revenue
            FROM ai.product_matches
            WHERE decision IN ('no_match', 'rejected') OR review_status = 'rejected'
            ORDER BY revenue DESC NULLS LAST""").fetchall()
        print(f"Unmatched names: {len(names)}")
        if not names:
            return

        vectors = embed(conn, [n["norm"] for n in names])
        groups = cluster(names, vectors, args.threshold)
        groups.sort(key=lambda g: -sum(float(m["revenue"] or 0) for m in g))
        print(f"Groups found: {len(groups)}")

        deadline = time.time() + args.time_budget * 60
        rows, llm_calls = [], 0
        for g in groups:
            members = [m["norm"] for m in g]
            top = max(g, key=lambda m: float(m["revenue"] or 0))
            name, category, named_by, conf = top["name"], None, "top_spelling", None

            use_llm = not args.no_llm and time.time() < deadline
            # cached AI names are reused even with --no-llm (no new model call then)
            listing = "\n".join(f"- {m['name']} (sold {m['sales_lines']} times)" for m in g[:12])
            answer = chat_json(conn,
                "You build a product catalog for an Egyptian retail shop. Answer only with JSON.",
                f"These names were typed by cashiers for what is probably ONE product:\n{listing}\n"
                "Give the clean catalog product name (same language as the names, fix typos, keep size/"
                "type if written), a short category in English (e.g. Packaging, Stationery, Food, "
                "Electronics, Services, Other) and your confidence (0 to 1).",
                NAME_SCHEMA, max_tokens=120, cache_only=not use_llm)
            llm_calls += 1 if use_llm else 0
            if answer and answer.get("product_name"):
                name, category = answer["product_name"].strip(), (answer.get("category") or "").strip() or None
                conf, named_by = answer.get("confidence"), "llm"
            if use_llm:
                print(f"    {llm_calls:>3}. {len(g)} names -> {name} [{category}]")

            price = conn.execute("""SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY unit_price) AS p
                                    FROM silver.invoice_lines WHERE product_name_norm = ANY(%s)""",
                                 (members,)).fetchone()["p"]
            group_id = hashlib.md5("|".join(sorted(members)).encode()).hexdigest()[:12]
            rows.append((group_id, name, category, named_by, conf, [m["name"] for m in g], len(g),
                         sum(int(m["sales_lines"] or 0) for m in g),
                         sum(float(m["revenue"] or 0) for m in g), price))

        # Replace suggestions, but keep the human decision of groups that still exist
        kept = {r["group_id"]: r["status"] for r in
                conn.execute("SELECT group_id, status FROM ai.catalog_suggestions").fetchall()}
        conn.execute("DELETE FROM ai.catalog_suggestions")
        with conn.cursor() as cur:
            cur.executemany("""
                INSERT INTO ai.catalog_suggestions (group_id, suggested_name, category, named_by, llm_confidence,
                    members, member_count, sales_lines, revenue, typical_price, status)
                VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)""",
                [r + (kept.get(r[0], "pending"),) for r in rows])
        conn.commit()

        total = sum(r[8] for r in rows)
        print(f"\nSuggested new catalog products: {len(rows)} (LLM named {llm_calls})")
        print(f"Revenue they cover: {total:,.0f} EGP")


if __name__ == "__main__":
    main()