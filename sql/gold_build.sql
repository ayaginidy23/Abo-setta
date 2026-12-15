-- =====================================================================
-- gold_build.sql
-- Builds the GOLD layer: a star schema (dimensions + facts) and KPI views.
--
-- Input : silver.* tables
-- Output: gold.dim_*   -> who / what / where / when  (surrogate integer keys)
--         gold.fact_*  -> measurable events (sales lines, payments, purchases, ...)
--         gold.kpi_*   -> ready business answers used by the dashboard and the AI agent
--         gold.v_sales -> one wide, easy view of sales (best table for BI tools and Text-to-SQL)
-- Special members in every dimension:
--         key  0 = 'Unknown'  (id exists in the source but not in the master table)
--         key -1 = 'Walk-in customer' / 'Manual product (not in catalog)' / 'No sales rep'
-- Runs as ONE transaction, full rebuild -> idempotent.
-- =====================================================================
BEGIN;

CREATE SCHEMA IF NOT EXISTS gold;

-- Drop facts first (they reference the dimensions), then dimensions
DROP TABLE IF EXISTS gold.fact_sales, gold.fact_sales_payments, gold.fact_purchases,
                     gold.fact_supplier_ledger, gold.fact_inventory_movements,
                     gold.fact_inventory_snapshot, gold.fact_expenses, gold.fact_approvals CASCADE;
DROP TABLE IF EXISTS gold.dim_date, gold.dim_branch, gold.dim_customer, gold.dim_product,
                     gold.dim_sales_rep, gold.dim_supplier CASCADE;


-- =====================================================================
-- DIMENSIONS
-- =====================================================================

-- dim_date: one row per calendar day covering every date found in the data
CREATE TABLE gold.dim_date AS
WITH bounds AS (
    SELECT COALESCE(min(d), current_date) AS d_min, COALESCE(max(d), current_date) AS d_max
    FROM (
        SELECT invoice_date AS d FROM silver.invoices          UNION ALL
        SELECT paid_at::date       FROM silver.invoice_payments UNION ALL
        SELECT purchase_date       FROM silver.purchases        UNION ALL
        SELECT entry_date          FROM silver.ledger           UNION ALL
        SELECT movement_ts::date   FROM silver.inventory_movements UNION ALL
        SELECT expense_date        FROM silver.expenses         UNION ALL
        SELECT requested_at::date  FROM silver.approvals
    ) all_dates
)
SELECT to_char(g, 'YYYYMMDD')::int          AS date_key,
       g::date                               AS date,
       extract(year    FROM g)::int          AS year,
       extract(quarter FROM g)::int          AS quarter,
       extract(month   FROM g)::int          AS month,
       to_char(g, 'YYYY-MM')                 AS year_month,
       to_char(g, 'FMMonth')                 AS month_name,
       extract(day     FROM g)::int          AS day,
       extract(isodow  FROM g)::int          AS day_of_week,       -- 1 = Monday ... 7 = Sunday
       to_char(g, 'FMDay')                   AS day_name,
       extract(isodow FROM g) IN (5, 6)      AS is_weekend         -- Egypt: Friday + Saturday
FROM bounds, generate_series(d_min, d_max, interval '1 day') g;
ALTER TABLE gold.dim_date ADD PRIMARY KEY (date_key);

-- dim_branch
CREATE TABLE gold.dim_branch (
    branch_key  INT PRIMARY KEY,
    branch_id   TEXT UNIQUE,
    branch_name TEXT
);
INSERT INTO gold.dim_branch VALUES (0, NULL, 'Unknown');
INSERT INTO gold.dim_branch
SELECT row_number() OVER (ORDER BY branch_id), branch_id, branch_name FROM silver.branches;

-- dim_customer (phone is NOT copied: gold is what the AI agent reads)
CREATE TABLE gold.dim_customer (
    customer_key   INT PRIMARY KEY,
    customer_id    TEXT UNIQUE,
    customer_name  TEXT,
    branch_id      TEXT,
    created_at     TIMESTAMP
);
INSERT INTO gold.dim_customer VALUES (0, NULL, 'Unknown', NULL, NULL),
                                     (-1, NULL, 'Walk-in customer', NULL, NULL);
INSERT INTO gold.dim_customer
SELECT row_number() OVER (ORDER BY customer_id), customer_id, customer_name, branch_id, created_at
FROM silver.customers;

-- dim_product
CREATE TABLE gold.dim_product (
    product_key        INT PRIMARY KEY,
    product_id         TEXT UNIQUE,
    sku                TEXT,
    product_name       TEXT,
    product_name_norm  TEXT,
    cost_price         NUMERIC,
    is_catalog         BOOLEAN          -- false for the special members
);
INSERT INTO gold.dim_product VALUES (0, NULL, NULL, 'Unknown', NULL, NULL, false),
                                    (-1, NULL, NULL, 'Manual product (not in catalog)', NULL, NULL, false);
INSERT INTO gold.dim_product
SELECT row_number() OVER (ORDER BY product_id), product_id, sku, product_name,
       product_name_norm, NULLIF(cost_price, 0), true
FROM silver.products;

-- dim_sales_rep
CREATE TABLE gold.dim_sales_rep (
    sales_rep_key   INT PRIMARY KEY,
    sales_rep_id    TEXT UNIQUE,
    sales_rep_name  TEXT,
    branch_id       TEXT,
    default_target  NUMERIC
);
INSERT INTO gold.dim_sales_rep VALUES (0, NULL, 'Unknown', NULL, NULL),
                                      (-1, NULL, 'No sales rep', NULL, NULL);
INSERT INTO gold.dim_sales_rep
SELECT row_number() OVER (ORDER BY sales_rep_id), sales_rep_id, sales_rep_name, branch_id, default_target
FROM silver.sales_reps;

-- dim_supplier
CREATE TABLE gold.dim_supplier (
    supplier_key   INT PRIMARY KEY,
    supplier_id    TEXT UNIQUE,
    supplier_name  TEXT,
    supplier_type  TEXT
);
INSERT INTO gold.dim_supplier VALUES (0, NULL, 'Unknown', NULL);
INSERT INTO gold.dim_supplier
SELECT row_number() OVER (ORDER BY supplier_id), supplier_id, supplier_name, supplier_type
FROM silver.suppliers;


-- =====================================================================
-- FACTS
-- =====================================================================

-- fact_sales  (grain = one invoice line)
-- The invoice-level reduction (subtotal - total) is spread over the lines in proportion
-- to their value, so SUM(net_amount) per invoice = invoice total.
CREATE TABLE gold.fact_sales AS
WITH line_sums AS (
    SELECT invoice_id, sum(line_total) AS lines_sum
    FROM silver.invoice_lines GROUP BY invoice_id
),
base AS (
    SELECT i.invoice_id, i.invoice_number, l.line_no, i.invoice_date,
           i.branch_id, i.customer_id, i.sales_rep_id,
           l.product_id, l.product_name, l.qty, l.unit_price, l.original_price, l.cost_price,
           l.line_total AS gross_amount,
           CASE WHEN s.lines_sum > 0
                THEN round(GREATEST(COALESCE(i.subtotal, s.lines_sum) - i.total, 0)
                           * l.line_total / s.lines_sum, 2)
                ELSE 0 END AS discount_amount,
           l.is_manual, l.is_price_overridden, l.has_cost, i.is_cancelled, i.edit_count
    FROM silver.invoice_lines l
    JOIN silver.invoices  i USING (invoice_id)
    JOIN line_sums        s USING (invoice_id)
)
SELECT to_char(b.invoice_date, 'YYYYMMDD')::int                          AS date_key,
       COALESCE(db.branch_key, 0)                                        AS branch_key,
       CASE WHEN b.customer_id IS NULL THEN -1
            ELSE COALESCE(dc.customer_key, 0) END                        AS customer_key,
       CASE WHEN b.product_id IS NULL THEN -1
            ELSE COALESCE(dp.product_key, 0) END                         AS product_key,
       CASE WHEN b.sales_rep_id IS NULL THEN -1
            ELSE COALESCE(dr.sales_rep_key, 0) END                       AS sales_rep_key,
       b.invoice_id, b.invoice_number, b.line_no,
       b.product_name                                                    AS line_product_name,
       b.qty, b.unit_price, b.original_price,
       b.gross_amount,
       b.discount_amount,
       b.gross_amount - b.discount_amount                                AS net_amount,
       b.qty * b.cost_price                                              AS cost_amount,
       CASE WHEN b.cost_price IS NOT NULL
            THEN b.gross_amount - b.discount_amount - b.qty * b.cost_price END AS gross_profit,
       b.is_manual, b.is_price_overridden, b.has_cost, b.is_cancelled, b.edit_count
FROM base b
LEFT JOIN gold.dim_branch    db ON db.branch_id    = b.branch_id
LEFT JOIN gold.dim_customer  dc ON dc.customer_id  = b.customer_id
LEFT JOIN gold.dim_product   dp ON dp.product_id   = b.product_id
LEFT JOIN gold.dim_sales_rep dr ON dr.sales_rep_id = b.sales_rep_id;
ALTER TABLE gold.fact_sales
    ADD PRIMARY KEY (invoice_id, line_no),
    ADD FOREIGN KEY (date_key)      REFERENCES gold.dim_date,
    ADD FOREIGN KEY (branch_key)    REFERENCES gold.dim_branch,
    ADD FOREIGN KEY (customer_key)  REFERENCES gold.dim_customer,
    ADD FOREIGN KEY (product_key)   REFERENCES gold.dim_product,
    ADD FOREIGN KEY (sales_rep_key) REFERENCES gold.dim_sales_rep;

-- fact_sales_payments  (grain = one payment received on a sales invoice)
CREATE TABLE gold.fact_sales_payments AS
SELECT to_char(COALESCE(p.paid_at::date, i.invoice_date), 'YYYYMMDD')::int AS date_key,
       COALESCE(db.branch_key, 0)                                          AS branch_key,
       CASE WHEN i.customer_id IS NULL THEN -1
            ELSE COALESCE(dc.customer_key, 0) END                          AS customer_key,
       p.invoice_id, p.payment_no, p.amount, p.method, p.source
FROM silver.invoice_payments p
JOIN silver.invoices i USING (invoice_id)
LEFT JOIN gold.dim_branch   db ON db.branch_id   = i.branch_id
LEFT JOIN gold.dim_customer dc ON dc.customer_id = i.customer_id;
ALTER TABLE gold.fact_sales_payments
    ADD PRIMARY KEY (invoice_id, payment_no),
    ADD FOREIGN KEY (date_key) REFERENCES gold.dim_date;

-- fact_purchases  (grain = one supplier purchase line)
CREATE TABLE gold.fact_purchases AS
SELECT to_char(p.purchase_date, 'YYYYMMDD')::int  AS date_key,
       COALESCE(db.branch_key, 0)                 AS branch_key,
       COALESCE(ds.supplier_key, 0)               AS supplier_key,
       CASE WHEN l.product_id IS NULL THEN -1
            ELSE COALESCE(dp.product_key, 0) END  AS product_key,
       p.purchase_id, p.purchase_number, l.line_no,
       l.product_name                             AS line_product_name,
       l.qty, l.unit_cost, l.planned_sale_price, l.line_total,
       p.is_cancelled
FROM silver.purchase_lines l
JOIN silver.purchases p USING (purchase_id)
LEFT JOIN gold.dim_branch   db ON db.branch_id   = p.branch_id
LEFT JOIN gold.dim_supplier ds ON ds.supplier_id = p.supplier_id
LEFT JOIN gold.dim_product  dp ON dp.product_id  = l.product_id;
ALTER TABLE gold.fact_purchases
    ADD PRIMARY KEY (purchase_id, line_no),
    ADD FOREIGN KEY (date_key) REFERENCES gold.dim_date;

-- fact_supplier_ledger  (grain = one money movement with a supplier / importer)
CREATE TABLE gold.fact_supplier_ledger AS
SELECT to_char(l.entry_date, 'YYYYMMDD')::int   AS date_key,
       COALESCE(db.branch_key, 0)               AS branch_key,
       COALESCE(ds.supplier_key, 0)             AS supplier_key,
       l.entry_id, l.party_type, l.party_id, l.party_name,
       l.kind, l.method, l.source,
       l.amount, l.treasury_effect
FROM silver.ledger l
LEFT JOIN gold.dim_branch   db ON db.branch_id   = l.branch_id
LEFT JOIN gold.dim_supplier ds ON ds.supplier_id = l.party_id;
ALTER TABLE gold.fact_supplier_ledger
    ADD PRIMARY KEY (entry_id),
    ADD FOREIGN KEY (date_key) REFERENCES gold.dim_date;

-- fact_inventory_movements  (grain = one stock movement)
CREATE TABLE gold.fact_inventory_movements AS
SELECT to_char(m.movement_ts::date, 'YYYYMMDD')::int AS date_key,
       COALESCE(dp.product_key, 0)                   AS product_key,
       m.movement_id, m.movement_type, m.location_id,
       m.delta, m.after_qty, m.reference
FROM silver.inventory_movements m
LEFT JOIN gold.dim_product dp ON dp.product_id = m.product_id;
ALTER TABLE gold.fact_inventory_movements ADD PRIMARY KEY (movement_id);

-- fact_inventory_snapshot  (grain = product x location, current stock)
CREATE TABLE gold.fact_inventory_snapshot AS
SELECT COALESCE(dp.product_key, 0)      AS product_key,
       b.location_id,
       b.qty_on_hand,
       dp.cost_price                    AS unit_cost,
       b.qty_on_hand * dp.cost_price    AS stock_value,
       b.updated_at
FROM silver.inventory_balances b
LEFT JOIN gold.dim_product dp ON dp.product_id = b.product_id;

-- fact_expenses  (grain = one expense)
CREATE TABLE gold.fact_expenses AS
SELECT to_char(e.expense_date, 'YYYYMMDD')::int AS date_key,
       e.expense_id, e.amount, e.reason, e.method
FROM silver.expenses e;
ALTER TABLE gold.fact_expenses
    ADD PRIMARY KEY (expense_id),
    ADD FOREIGN KEY (date_key) REFERENCES gold.dim_date;

-- fact_approvals  (grain = one approval request, mostly manual products)
CREATE TABLE gold.fact_approvals AS
SELECT to_char(a.requested_at::date, 'YYYYMMDD')::int AS date_key,
       CASE WHEN a.product_id IS NULL THEN -1
            ELSE COALESCE(dp.product_key, 0) END     AS product_key,
       a.source_row_id                               AS approval_row_id,
       a.approval_type, a.status, a.invoice_number,
       a.product_name, a.product_name_norm,
       a.qty, a.unit_price, a.line_total, a.is_manual
FROM silver.approvals a
LEFT JOIN gold.dim_product dp ON dp.product_id = a.product_id;
ALTER TABLE gold.fact_approvals ADD PRIMARY KEY (approval_row_id);

-- Indexes on the foreign keys used by the dashboard filters
CREATE INDEX ON gold.fact_sales (date_key);
CREATE INDEX ON gold.fact_sales (customer_key);
CREATE INDEX ON gold.fact_sales (product_key);
CREATE INDEX ON gold.fact_purchases (date_key);
CREATE INDEX ON gold.fact_supplier_ledger (date_key);


-- =====================================================================
-- WIDE SALES VIEW (for BI tools and the Text-to-SQL agent: no joins needed)
-- =====================================================================
CREATE VIEW gold.v_sales AS
SELECT d.date, d.year_month, d.day_name, d.is_weekend,
       f.invoice_number, f.line_no,
       b.branch_name, c.customer_name, r.sales_rep_name,
       COALESCE(p.product_name, f.line_product_name) AS product_name,
       p.is_catalog,
       f.qty, f.unit_price, f.gross_amount, f.discount_amount, f.net_amount,
       f.cost_amount, f.gross_profit,
       f.is_manual, f.is_price_overridden, f.has_cost, f.is_cancelled
FROM gold.fact_sales f
JOIN gold.dim_date      d USING (date_key)
JOIN gold.dim_branch    b USING (branch_key)
JOIN gold.dim_customer  c USING (customer_key)
JOIN gold.dim_product   p USING (product_key)
JOIN gold.dim_sales_rep r USING (sales_rep_key);


-- =====================================================================
-- KPI VIEWS (cancelled invoices are always excluded from sales KPIs)
-- =====================================================================

-- Daily sales
CREATE VIEW gold.kpi_daily_sales AS
SELECT d.date,
       count(DISTINCT f.invoice_id)                                       AS invoices,
       sum(f.qty)                                                          AS items_sold,
       sum(f.net_amount)                                                   AS revenue,
       sum(f.gross_profit)                                                 AS gross_profit_known_cost,
       round(sum(f.net_amount) / NULLIF(count(DISTINCT f.invoice_id), 0), 2) AS avg_invoice_value
FROM gold.fact_sales f
JOIN gold.dim_date d USING (date_key)
WHERE NOT f.is_cancelled
GROUP BY d.date;

-- Monthly business summary: sales, profit, purchases, expenses
CREATE VIEW gold.kpi_monthly_summary AS
WITH s AS (
    SELECT d.year_month,
           count(DISTINCT f.invoice_id)                          AS invoices,
           sum(f.net_amount)                                     AS revenue,
           sum(f.gross_profit)                                   AS gross_profit_known_cost,
           round(100.0 * sum(f.net_amount) FILTER (WHERE f.has_cost)
                 / NULLIF(sum(f.net_amount), 0), 1)             AS pct_revenue_with_known_cost
    FROM gold.fact_sales f JOIN gold.dim_date d USING (date_key)
    WHERE NOT f.is_cancelled GROUP BY d.year_month
),
p AS (
    SELECT d.year_month, sum(f.line_total) AS purchases
    FROM gold.fact_purchases f JOIN gold.dim_date d USING (date_key)
    WHERE NOT f.is_cancelled GROUP BY d.year_month
),
e AS (
    SELECT d.year_month, sum(f.amount) AS expenses
    FROM gold.fact_expenses f JOIN gold.dim_date d USING (date_key)
    GROUP BY d.year_month
)
SELECT m.year_month,
       COALESCE(s.invoices, 0)                  AS invoices,
       COALESCE(s.revenue, 0)                   AS revenue,
       COALESCE(s.gross_profit_known_cost, 0)   AS gross_profit_known_cost,
       s.pct_revenue_with_known_cost,
       COALESCE(p.purchases, 0)                 AS purchases,
       COALESCE(e.expenses, 0)                  AS expenses,
       COALESCE(s.gross_profit_known_cost, 0) - COALESCE(e.expenses, 0) AS profit_after_expenses
FROM (SELECT year_month FROM s UNION SELECT year_month FROM p UNION SELECT year_month FROM e) m
LEFT JOIN s USING (year_month)
LEFT JOIN p USING (year_month)
LEFT JOIN e USING (year_month)
ORDER BY m.year_month;

-- Product performance + ABC classification (A = top 80% of revenue, B = next 15%, C = rest)
CREATE VIEW gold.kpi_product_abc AS
WITH s AS (
    SELECT COALESCE(p.product_name, f.line_product_name) AS product_name,
           bool_or(p.is_catalog)                        AS is_catalog,
           sum(f.qty)                                   AS qty_sold,
           sum(f.net_amount)                            AS revenue,
           sum(f.gross_profit)                          AS gross_profit_known_cost,
           count(DISTINCT f.invoice_id)                 AS invoices
    FROM gold.fact_sales f JOIN gold.dim_product p USING (product_key)
    WHERE NOT f.is_cancelled
    GROUP BY 1
),
r AS (
    SELECT s.*,
           sum(revenue) OVER (ORDER BY revenue DESC, product_name ROWS UNBOUNDED PRECEDING)
               / NULLIF(sum(revenue) OVER (), 0) AS cum_share,
           sum(revenue) OVER ()                 AS total_revenue
    FROM s
)
SELECT product_name, is_catalog, qty_sold, revenue, gross_profit_known_cost, invoices,
       round(100 * cum_share, 1) AS cumulative_revenue_pct,
       -- classify by the share reached BEFORE this product: the product that crosses 80% is still A
       CASE WHEN cum_share - revenue / NULLIF(total_revenue, 0) < 0.80 THEN 'A'
            WHEN cum_share - revenue / NULLIF(total_revenue, 0) < 0.95 THEN 'B'
            ELSE 'C' END        AS abc_class
FROM r
ORDER BY revenue DESC;

-- Customer RFM segmentation (reference date = last sales date in the data, not today)
CREATE VIEW gold.kpi_customer_rfm AS
WITH base AS (
    SELECT f.customer_key,
           max(d.date)                   AS last_purchase,
           count(DISTINCT f.invoice_id)  AS frequency,
           sum(f.net_amount)             AS monetary
    FROM gold.fact_sales f JOIN gold.dim_date d USING (date_key)
    WHERE NOT f.is_cancelled AND f.customer_key > 0       -- real customers only
    GROUP BY f.customer_key
),
ref AS (
    SELECT max(d.date) AS ref_date
    FROM gold.fact_sales f JOIN gold.dim_date d USING (date_key)
),
scored AS (
    SELECT b.*, ref.ref_date - b.last_purchase                 AS recency_days,
           ntile(5) OVER (ORDER BY ref.ref_date - b.last_purchase DESC) AS r_score,  -- 5 = most recent
           ntile(5) OVER (ORDER BY b.frequency)                AS f_score,           -- 5 = most frequent
           ntile(5) OVER (ORDER BY b.monetary)                 AS m_score            -- 5 = spends most
    FROM base b, ref
)
SELECT c.customer_id, c.customer_name,
       s.last_purchase, s.recency_days, s.frequency, round(s.monetary, 2) AS monetary,
       s.r_score, s.f_score, s.m_score,
       s.r_score::text || s.f_score::text || s.m_score::text AS rfm_code,
       CASE
           WHEN s.r_score >= 4 AND s.f_score >= 4 THEN 'Champions'
           WHEN s.r_score >= 3 AND s.f_score >= 3 THEN 'Loyal'
           WHEN s.r_score >= 4 AND s.f_score <= 2 THEN 'New / Promising'
           WHEN s.r_score <= 2 AND s.f_score >= 3 THEN 'At Risk'
           WHEN s.r_score <= 2 AND s.f_score <= 2 THEN 'Lost / Hibernating'
           ELSE 'Needs Attention'
       END AS rfm_segment
FROM scored s JOIN gold.dim_customer c USING (customer_key)
ORDER BY s.monetary DESC;

-- Sales rep performance vs monthly target
CREATE VIEW gold.kpi_sales_rep_performance AS
WITH s AS (
    SELECT f.sales_rep_key, d.year_month,
           count(DISTINCT f.invoice_id) AS invoices,
           sum(f.net_amount)            AS revenue
    FROM gold.fact_sales f JOIN gold.dim_date d USING (date_key)
    WHERE NOT f.is_cancelled
    GROUP BY f.sales_rep_key, d.year_month
)
SELECT r.sales_rep_name, s.year_month, s.invoices, s.revenue,
       COALESCE(t.target_amount, NULLIF(r.default_target, 0)) AS target,
       round(100.0 * s.revenue
             / NULLIF(COALESCE(t.target_amount, NULLIF(r.default_target, 0)), 0), 1) AS achievement_pct
FROM s
JOIN gold.dim_sales_rep r USING (sales_rep_key)
LEFT JOIN silver.sales_targets t
       ON t.sales_rep_id = r.sales_rep_id AND t.target_month = s.year_month
ORDER BY s.year_month, s.revenue DESC;

-- Inventory health: stock on hand vs what purchases and sales say it should be.
-- expected_qty = purchased - sold (catalog products). A big gap = sales are not deducted from stock.
CREATE VIEW gold.kpi_inventory_health AS
WITH sold AS (
    SELECT product_key, sum(qty) AS qty_sold
    FROM gold.fact_sales WHERE NOT is_cancelled AND product_key > 0 GROUP BY product_key
),
bought AS (
    SELECT product_key, sum(qty) AS qty_purchased
    FROM gold.fact_purchases WHERE NOT is_cancelled AND product_key > 0 GROUP BY product_key
),
stock AS (
    SELECT product_key, sum(qty_on_hand) AS qty_on_hand, sum(stock_value) AS stock_value
    FROM gold.fact_inventory_snapshot GROUP BY product_key
)
SELECT p.product_name,
       COALESCE(st.qty_on_hand, 0)                               AS qty_on_hand,
       COALESCE(b.qty_purchased, 0)                              AS qty_purchased,
       COALESCE(s.qty_sold, 0)                                   AS qty_sold,
       COALESCE(b.qty_purchased, 0) - COALESCE(s.qty_sold, 0)    AS expected_qty,
       COALESCE(st.qty_on_hand, 0)
         - (COALESCE(b.qty_purchased, 0) - COALESCE(s.qty_sold, 0)) AS stock_gap,
       st.stock_value
FROM gold.dim_product p
LEFT JOIN stock  st USING (product_key)
LEFT JOIN bought b  USING (product_key)
LEFT JOIN sold   s  USING (product_key)
WHERE p.is_catalog
ORDER BY abs(COALESCE(st.qty_on_hand, 0)
             - (COALESCE(b.qty_purchased, 0) - COALESCE(s.qty_sold, 0))) DESC;

-- Payment methods used by customers
CREATE VIEW gold.kpi_payment_methods AS
SELECT COALESCE(method, 'unknown') AS method,
       count(*)                     AS payments,
       sum(amount)                  AS amount,
       round(100.0 * sum(amount) / NULLIF(sum(sum(amount)) OVER (), 0), 1) AS pct_of_amount
FROM gold.fact_sales_payments
GROUP BY 1
ORDER BY amount DESC;

-- Supplier / importer balances from the ledger
CREATE VIEW gold.kpi_supplier_balances AS
SELECT party_type, party_name,
       count(*)                                              AS entries,
       sum(amount) FILTER (WHERE kind = 'manual_balance')    AS opening_balances,
       sum(amount) FILTER (WHERE kind = 'settlement')        AS settled,
       sum(treasury_effect)                                  AS net_cash_effect,
       max(date_key)                                         AS last_entry_date_key
FROM gold.fact_supplier_ledger
GROUP BY party_type, party_name
ORDER BY settled DESC NULLS LAST;

-- Business process health: the pain points found during the audit, as live numbers
CREATE VIEW gold.kpi_process_health AS
SELECT
    (SELECT count(*) FROM gold.fact_sales WHERE NOT is_cancelled)                      AS sales_lines,
    (SELECT round(100.0 * avg(is_manual::int), 1)
       FROM gold.fact_sales WHERE NOT is_cancelled)                                   AS pct_lines_manual_product,
    (SELECT round(100.0 * avg((NOT has_cost)::int), 1)
       FROM gold.fact_sales WHERE NOT is_cancelled)                                   AS pct_lines_without_cost,
    (SELECT round(100.0 * avg(is_price_overridden::int), 1)
       FROM gold.fact_sales WHERE NOT is_cancelled)                                   AS pct_lines_price_overridden,
    (SELECT count(*) FROM silver.invoices WHERE is_cancelled)                          AS cancelled_invoices,
    (SELECT count(*) FROM silver.invoices WHERE edit_count > 1)                        AS invoices_edited_more_than_once,
    (SELECT count(*) FROM gold.fact_approvals WHERE status = 'pending')                AS pending_approvals,
    (SELECT count(*) FROM gold.fact_inventory_movements
      WHERE movement_type ILIKE '%sale%')                                              AS stock_movements_from_sales,
    (SELECT count(*) FROM gold.dim_customer WHERE customer_key > 0)                    AS customers,
    (SELECT round(100.0 * avg((customer_key = -1)::int), 1)
       FROM gold.fact_sales WHERE NOT is_cancelled)                                   AS pct_lines_walk_in;

COMMIT;

ANALYZE;

-- Summary of what was built
SELECT 'dim_date' AS object, count(*) AS rows FROM gold.dim_date UNION ALL
SELECT 'dim_branch', count(*) FROM gold.dim_branch UNION ALL
SELECT 'dim_customer', count(*) FROM gold.dim_customer UNION ALL
SELECT 'dim_product', count(*) FROM gold.dim_product UNION ALL
SELECT 'dim_sales_rep', count(*) FROM gold.dim_sales_rep UNION ALL
SELECT 'dim_supplier', count(*) FROM gold.dim_supplier UNION ALL
SELECT 'fact_sales', count(*) FROM gold.fact_sales UNION ALL
SELECT 'fact_sales_payments', count(*) FROM gold.fact_sales_payments UNION ALL
SELECT 'fact_purchases', count(*) FROM gold.fact_purchases UNION ALL
SELECT 'fact_supplier_ledger', count(*) FROM gold.fact_supplier_ledger UNION ALL
SELECT 'fact_inventory_movements', count(*) FROM gold.fact_inventory_movements UNION ALL
SELECT 'fact_inventory_snapshot', count(*) FROM gold.fact_inventory_snapshot UNION ALL
SELECT 'fact_expenses', count(*) FROM gold.fact_expenses UNION ALL
SELECT 'fact_approvals', count(*) FROM gold.fact_approvals;

SELECT * FROM gold.kpi_process_health;