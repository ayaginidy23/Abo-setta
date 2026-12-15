-- =====================================================================
-- gold_ai_enrichment.sql
-- Uses the AI product matches to repair what the source system cannot give:
-- a catalog product, a cost and a profit for every hand-typed sales line.
--
-- Input : gold.* + ai.product_matches (filled by ai/product_matching.py; may be empty)
-- Output: gold.v_sales_enriched          -> every sales line with its catalog product (direct or AI)
--         gold.kpi_ai_product_matching   -> how much revenue is now linked to the catalog
--         gold.kpi_inventory_health_ai   -> stock gap when AI-matched sales are deducted
-- Accepted match = (AI decision 'matched' and not rejected by a human) OR approved by a human.
-- Safe to run before the AI step: with no matches, everything is simply 'unmatched'.
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS ai;

CREATE TABLE IF NOT EXISTS ai.product_matches (
    manual_name_norm        TEXT PRIMARY KEY,
    manual_name             TEXT,
    sales_lines             INT,
    revenue                 NUMERIC,
    catalog_product_id      TEXT,
    catalog_product_name    TEXT,
    similarity              NUMERIC,
    second_best_similarity  NUMERIC,
    method                  TEXT,
    decision                TEXT,
    llm_confidence          NUMERIC,
    llm_reason              TEXT,
    review_status           TEXT DEFAULT 'pending',
    matched_at              TIMESTAMPTZ DEFAULT now()
);

DROP VIEW IF EXISTS gold.kpi_inventory_health_ai, gold.kpi_ai_product_matching,
                    gold.v_sales_enriched, ai.v_accepted_matches CASCADE;

CREATE VIEW ai.v_accepted_matches AS
SELECT manual_name_norm, catalog_product_id
FROM ai.product_matches
WHERE catalog_product_id IS NOT NULL
  AND ((decision = 'matched' AND review_status <> 'rejected') OR review_status = 'approved');

-- Every non-cancelled sales line + the catalog product it belongs to
CREATE VIEW gold.v_sales_enriched AS
SELECT d.date, d.year_month,
       f.invoice_number, f.line_no,
       b.branch_name, c.customer_name, r.sales_rep_name,
       f.line_product_name                                   AS sold_as,
       COALESCE(pd.product_id,   pm.product_id)              AS catalog_product_id,
       COALESCE(pd.product_name, pm.product_name)            AS catalog_product_name,
       CASE WHEN f.product_key > 0                THEN 'catalog'
            WHEN pm.product_id IS NOT NULL        THEN 'ai_matched'
            ELSE 'unmatched' END                             AS product_source,
       f.qty, f.unit_price, f.net_amount,
       COALESCE(pd.cost_price, pm.cost_price)                AS unit_cost_estimated,
       f.qty * COALESCE(pd.cost_price, pm.cost_price)        AS cost_estimated,
       f.net_amount - f.qty * COALESCE(pd.cost_price, pm.cost_price) AS gross_profit_estimated
FROM gold.fact_sales f
JOIN gold.dim_date      d USING (date_key)
JOIN gold.dim_branch    b USING (branch_key)
JOIN gold.dim_customer  c USING (customer_key)
JOIN gold.dim_sales_rep r USING (sales_rep_key)
LEFT JOIN gold.dim_product pd
       ON pd.product_key = f.product_key AND f.product_key > 0
LEFT JOIN ai.v_accepted_matches m
       ON f.product_key <= 0 AND m.manual_name_norm = silver.norm_name(f.line_product_name)
LEFT JOIN gold.dim_product pm
       ON pm.product_id = m.catalog_product_id
WHERE NOT f.is_cancelled;

-- How much of the business is now linked to the catalog (before AI: 0%)
CREATE VIEW gold.kpi_ai_product_matching AS
SELECT product_source,
       count(*)                                                        AS sales_lines,
       sum(net_amount)                                                 AS revenue,
       round(100.0 * sum(net_amount) / NULLIF(sum(sum(net_amount)) OVER (), 0), 1) AS pct_of_revenue,
       sum(gross_profit_estimated)                                     AS gross_profit_estimated
FROM gold.v_sales_enriched
GROUP BY product_source
ORDER BY revenue DESC;

-- Stock check again, now that AI-matched sales can be deducted
CREATE VIEW gold.kpi_inventory_health_ai AS
WITH sold AS (
    SELECT catalog_product_id AS product_id, sum(qty) AS qty_sold
    FROM gold.v_sales_enriched WHERE catalog_product_id IS NOT NULL GROUP BY 1
),
bought AS (
    SELECT p.product_id, sum(f.qty) AS qty_purchased
    FROM gold.fact_purchases f JOIN gold.dim_product p USING (product_key)
    WHERE NOT f.is_cancelled AND p.is_catalog GROUP BY 1
),
stock AS (
    SELECT p.product_id, sum(s.qty_on_hand) AS qty_on_hand
    FROM gold.fact_inventory_snapshot s JOIN gold.dim_product p USING (product_key)
    WHERE p.is_catalog GROUP BY 1
)
SELECT p.product_name,
       COALESCE(st.qty_on_hand, 0)                                AS qty_in_system,
       COALESCE(b.qty_purchased, 0)                               AS qty_purchased,
       COALESCE(s.qty_sold, 0)                                    AS qty_sold_ai_matched,
       COALESCE(b.qty_purchased, 0) - COALESCE(s.qty_sold, 0)     AS qty_expected,
       COALESCE(st.qty_on_hand, 0)
         - (COALESCE(b.qty_purchased, 0) - COALESCE(s.qty_sold, 0)) AS overstated_by
FROM gold.dim_product p
LEFT JOIN stock  st USING (product_id)
LEFT JOIN bought b  USING (product_id)
LEFT JOIN sold   s  USING (product_id)
WHERE p.is_catalog
ORDER BY 6 DESC;

SELECT * FROM gold.kpi_ai_product_matching;