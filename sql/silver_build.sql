-- =====================================================================
-- silver_build.sql
-- Builds the SILVER layer for ALL 25 source stores:
--   * 18 stores with data -> clean, typed, deduplicated tables (explicit rules per table)
--   *  7 empty stores     -> ready-made generic tables (record_id, created_at, record JSONB)
--                           so the pipeline does not break when they start receiving data
--   * audit.source_catalog -> one row per source store: rows, silver table, status
--
-- Input : explore.* views (bronze JSON flattened to text columns) + bronze.* tables
-- Output: silver.* tables + rejected rows in audit.quarantine (with the reason)
-- Rules : - "" -> NULL, text trimmed, Arabic names normalized for matching
--         - numbers / booleans / Cairo timestamps cast safely (bad values -> NULL, never crash)
--         - duplicates by id: keep the newest version only
--         - lineage: every row keeps source_row_id = bronze._row_id it came from
--         - columns proven useless by column_stats (always empty / always same) are not copied
--         - password_hash and other user data are NEVER copied
-- Runs as ONE transaction: if anything fails, the old silver stays untouched.
-- Full rebuild every run -> idempotent (same input = same output).
-- =====================================================================
BEGIN;

DELETE FROM audit.quarantine WHERE layer = 'silver';   -- fresh results for this run


-- ---------------------------------------------------------------------
-- DIMENSIONS (reference data). Rows without id are skipped; newest version kept.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS silver.branches CASCADE;
CREATE TABLE silver.branches AS
SELECT DISTINCT ON (silver.clean_text(id))
       silver.clean_text(id)        AS branch_id,
       silver.clean_text(name)      AS branch_name,
       silver.clean_text(address)   AS address,
       silver.to_ts(created_at)     AS created_at,
       _row_id                      AS source_row_id
FROM explore.branches
WHERE silver.clean_text(id) IS NOT NULL
ORDER BY silver.clean_text(id), _row_id DESC;
ALTER TABLE silver.branches ADD PRIMARY KEY (branch_id);

DROP TABLE IF EXISTS silver.customers CASCADE;
CREATE TABLE silver.customers AS
SELECT DISTINCT ON (silver.clean_text(id))
       silver.clean_text(id)         AS customer_id,
       silver.clean_text(name)       AS customer_name,
       silver.norm_name(name)        AS customer_name_norm,   -- for duplicate detection
       silver.clean_phone(phone)     AS phone,
       silver.clean_text(branch_id)  AS branch_id,
       silver.to_ts(created_at)      AS created_at,
       _row_id                       AS source_row_id
FROM explore.customers
WHERE silver.clean_text(id) IS NOT NULL
ORDER BY silver.clean_text(id), _row_id DESC;
ALTER TABLE silver.customers ADD PRIMARY KEY (customer_id);

DROP TABLE IF EXISTS silver.suppliers CASCADE;
CREATE TABLE silver.suppliers AS
SELECT DISTINCT ON (silver.clean_text(id))
       silver.clean_text(id)         AS supplier_id,
       silver.clean_text(name)       AS supplier_name,
       silver.norm_name(name)        AS supplier_name_norm,
       silver.clean_phone(phone)     AS phone,
       silver.clean_text(type)       AS supplier_type,
       silver.to_ts(created_at)      AS created_at,
       _row_id                       AS source_row_id
FROM explore.suppliers
WHERE silver.clean_text(id) IS NOT NULL
ORDER BY silver.clean_text(id), _row_id DESC;
ALTER TABLE silver.suppliers ADD PRIMARY KEY (supplier_id);

DROP TABLE IF EXISTS silver.products CASCADE;
CREATE TABLE silver.products AS
SELECT DISTINCT ON (silver.clean_text(id))
       silver.clean_text(id)          AS product_id,
       silver.clean_text(sku)         AS sku,
       silver.clean_text(name)        AS product_name,
       silver.norm_name(name)         AS product_name_norm,
       silver.to_num(cost_price)      AS cost_price,
       silver.to_num(sale_price)      AS catalog_sale_price,   -- same value for all products (see column_stats)
       silver.to_ts(created_at)       AS created_at,
       _row_id                        AS source_row_id
FROM explore.products
WHERE silver.clean_text(id) IS NOT NULL
ORDER BY silver.clean_text(id), _row_id DESC;
ALTER TABLE silver.products ADD PRIMARY KEY (product_id);

-- Sales representatives (the "sales" store holds people, not sales transactions)
DROP TABLE IF EXISTS silver.sales_reps CASCADE;
CREATE TABLE silver.sales_reps AS
SELECT DISTINCT ON (silver.clean_text(id))
       silver.clean_text(id)         AS sales_rep_id,
       silver.clean_text(name)       AS sales_rep_name,
       silver.clean_text(branch_id)  AS branch_id,
       silver.to_num(target)         AS default_target,
       silver.to_ts(created_at)      AS created_at,
       _row_id                       AS source_row_id
FROM explore.sales
WHERE silver.clean_text(id) IS NOT NULL
ORDER BY silver.clean_text(id), _row_id DESC;
ALTER TABLE silver.sales_reps ADD PRIMARY KEY (sales_rep_id);

-- Monthly targets: {"targets": {"2026-10": 5000}} -> one row per rep per month
DROP TABLE IF EXISTS silver.sales_targets CASCADE;
CREATE TABLE silver.sales_targets AS
SELECT b.payload ->> 'id'              AS sales_rep_id,
       t.key                           AS target_month,       -- 'YYYY-MM'
       silver.to_num(t.value #>> '{}') AS target_amount,
       b._row_id                       AS source_row_id
FROM bronze.sales b,
     jsonb_each(CASE WHEN jsonb_typeof(b.payload -> 'targets') = 'object'
                     THEN b.payload -> 'targets' ELSE '{}'::jsonb END) t;


-- ---------------------------------------------------------------------
-- SALES INVOICES (header)  -> silver.invoices
-- ---------------------------------------------------------------------
CREATE TEMP TABLE stg_invoices ON COMMIT DROP AS
SELECT s.*,
       CASE
           WHEN invoice_id IS NULL THEN 'missing invoice id'
           WHEN rn > 1             THEN 'duplicate invoice id (older version)'
           WHEN invoice_ts IS NULL THEN 'invalid or missing invoice date'
           WHEN total IS NULL      THEN 'total is missing or not a number'
           WHEN total < 0          THEN 'negative total'
       END AS reject_reason
FROM (
    SELECT i._row_id                                     AS source_row_id,
           silver.clean_text(i.id)                       AS invoice_id,
           silver.clean_text(i.number)                   AS invoice_number,
           COALESCE(silver.to_ts(i.invoice_date), silver.to_ts(i.date),
                    silver.to_ts(i.created_at))          AS invoice_ts,
           silver.to_ts(i.created_at)                    AS created_at,
           silver.to_ts(i.updated_at)                    AS updated_at,
           silver.clean_text(i.branch_id)                AS branch_id,
           silver.clean_text(i.customer_id)              AS customer_id,
           silver.clean_text(i.customer_name)            AS customer_name,
           silver.clean_phone(i.customer_phone)          AS customer_phone,
           silver.clean_text(i.account_party_type)       AS account_party_type,
           silver.clean_text(i.account_party_id)         AS account_party_id,
           silver.to_bool(i.is_supplier_importer)        AS is_supplier_importer,
           silver.clean_text(i.sales_id)                 AS sales_rep_id,
           silver.clean_text(i.status)                   AS status,
           (silver.clean_text(i.cancelled_at) IS NOT NULL
               OR i.status ILIKE 'cancel%')              AS is_cancelled,
           silver.to_ts(i.cancelled_at)                  AS cancelled_at,
           silver.to_bool(i.stock_applied)               AS stock_applied,
           silver.to_num(i.subtotal)                     AS subtotal,
           COALESCE(silver.to_num(i.discount), 0)        AS discount,
           silver.clean_text(i.discount_reason)          AS discount_reason,
           silver.to_num(i.total)                        AS total,
           silver.to_ts(i.due_date)                      AS due_date,
           silver.to_num(i.version)::int                 AS version,
           CASE WHEN left(btrim(i.versions), 1) = '['
                THEN jsonb_array_length(i.versions::jsonb) ELSE 0 END AS edit_count,
           row_number() OVER (PARTITION BY silver.clean_text(i.id)
                              ORDER BY silver.to_ts(i.updated_at) DESC NULLS LAST,
                                       i._row_id DESC)  AS rn
    FROM explore.invoices i
) s;

INSERT INTO audit.quarantine (layer, table_name, record_id, source_row_id, reason)
SELECT 'silver', 'invoices', invoice_id, source_row_id, reject_reason
FROM stg_invoices WHERE reject_reason IS NOT NULL;

DROP TABLE IF EXISTS silver.invoices CASCADE;
CREATE TABLE silver.invoices AS
SELECT *, invoice_ts::date AS invoice_date
FROM stg_invoices WHERE reject_reason IS NULL;
ALTER TABLE silver.invoices DROP COLUMN rn, DROP COLUMN reject_reason;
ALTER TABLE silver.invoices ADD PRIMARY KEY (invoice_id);


-- ---------------------------------------------------------------------
-- SALES INVOICE LINES (from invoices.items)  -> silver.invoice_lines
-- Only lines of kept invoices (parent_row_id = the kept bronze row) are accepted.
-- ---------------------------------------------------------------------
CREATE TEMP TABLE stg_invoice_lines ON COMMIT DROP AS
SELECT x.*,
       CASE
           WHEN x.source_row_id NOT IN (SELECT source_row_id FROM silver.invoices)
                                                       THEN 'parent invoice rejected or older duplicate'
           WHEN x.qty IS NULL OR x.qty <= 0            THEN 'qty missing or <= 0'
           WHEN x.unit_price IS NULL OR x.unit_price < 0 THEN 'unit price missing or negative'
       END AS reject_reason
FROM (
    SELECT l.parent_row_id                              AS source_row_id,
           l.parent_id                                  AS invoice_id,
           l.line_no::int                               AS line_no,
           silver.clean_text(l.product_id)              AS product_id,
           silver.clean_text(l.name)                    AS product_name,
           silver.norm_name(l.name)                     AS product_name_norm,
           silver.to_num(l.qty)                         AS qty,
           silver.to_num(l.unit_price)                  AS unit_price,
           silver.to_num(l.original_price)              AS original_price,
           NULLIF(silver.to_num(l.cost_price), 0)       AS cost_price,      -- 0 means "unknown cost"
           COALESCE(silver.to_num(l.line_total),
                    silver.to_num(l.qty) * silver.to_num(l.unit_price)) AS line_total,
           COALESCE(silver.to_bool(l.manual), false)    AS is_manual,       -- product typed by hand, not from catalog
           silver.clean_text(l.price_override_reason)   AS price_override_reason,
           silver.clean_text(l.location_id)             AS location_id
    FROM explore.invoices__items l
) x;

INSERT INTO audit.quarantine (layer, table_name, record_id, source_row_id, reason)
SELECT 'silver', 'invoice_lines', invoice_id || '#' || line_no, source_row_id, reject_reason
FROM stg_invoice_lines WHERE reject_reason IS NOT NULL;

DROP TABLE IF EXISTS silver.invoice_lines CASCADE;
CREATE TABLE silver.invoice_lines AS
SELECT *,
       (original_price IS NOT NULL AND unit_price <> original_price) AS is_price_overridden,
       (cost_price IS NOT NULL)                                      AS has_cost
FROM stg_invoice_lines WHERE reject_reason IS NULL;
ALTER TABLE silver.invoice_lines DROP COLUMN reject_reason;
ALTER TABLE silver.invoice_lines ADD PRIMARY KEY (invoice_id, line_no);


-- ---------------------------------------------------------------------
-- PAYMENTS RECEIVED ON SALES INVOICES (from invoices.payments)
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS silver.invoice_payments CASCADE;
CREATE TABLE silver.invoice_payments AS
SELECT p.parent_row_id                         AS source_row_id,
       p.parent_id                             AS invoice_id,
       p.line_no::int                          AS payment_no,
       silver.clean_text(p.id)                 AS payment_id,
       silver.to_ts(p.date)                    AS paid_at,
       silver.to_num(p.amount)                 AS amount,
       silver.norm_method(p.method)            AS method,
       silver.clean_text(p.receipt_number)     AS receipt_number,
       silver.clean_text(p.source)             AS source
FROM explore.invoices__payments p
WHERE p.parent_row_id IN (SELECT source_row_id FROM silver.invoices)
  AND silver.to_num(p.amount) IS NOT NULL;


-- ---------------------------------------------------------------------
-- SUPPLIER PURCHASES (header) -> silver.purchases
-- ---------------------------------------------------------------------
CREATE TEMP TABLE stg_purchases ON COMMIT DROP AS
SELECT s.*,
       CASE
           WHEN purchase_id IS NULL THEN 'missing purchase id'
           WHEN rn > 1              THEN 'duplicate purchase id (older version)'
           WHEN purchase_ts IS NULL THEN 'invalid or missing purchase date'
           WHEN total IS NULL       THEN 'total is missing or not a number'
           WHEN total < 0           THEN 'negative total'
       END AS reject_reason
FROM (
    SELECT p._row_id                                    AS source_row_id,
           silver.clean_text(p.id)                      AS purchase_id,
           silver.clean_text(p.number)                  AS purchase_number,
           COALESCE(silver.to_ts(p.invoice_date), silver.to_ts(p.date)) AS purchase_ts,
           silver.to_ts(p.updated_at)                   AS updated_at,
           silver.clean_text(p.branch_id)               AS branch_id,
           silver.clean_text(p.supplier_id)             AS supplier_id,
           silver.clean_text(p.supplier_name)           AS supplier_name,
           silver.clean_text(p.status)                  AS status,
           (silver.clean_text(p.cancelled_at) IS NOT NULL
               OR p.status ILIKE 'cancel%')             AS is_cancelled,
           silver.to_num(p.total)                       AS total,
           row_number() OVER (PARTITION BY silver.clean_text(p.id)
                              ORDER BY silver.to_ts(p.updated_at) DESC NULLS LAST,
                                       p._row_id DESC) AS rn
    FROM explore.supplier_purchases p
) s;

INSERT INTO audit.quarantine (layer, table_name, record_id, source_row_id, reason)
SELECT 'silver', 'purchases', purchase_id, source_row_id, reject_reason
FROM stg_purchases WHERE reject_reason IS NOT NULL;

DROP TABLE IF EXISTS silver.purchases CASCADE;
CREATE TABLE silver.purchases AS
SELECT *, purchase_ts::date AS purchase_date
FROM stg_purchases WHERE reject_reason IS NULL;
ALTER TABLE silver.purchases DROP COLUMN rn, DROP COLUMN reject_reason;
ALTER TABLE silver.purchases ADD PRIMARY KEY (purchase_id);


-- ---------------------------------------------------------------------
-- SUPPLIER PURCHASE LINES (from supplier_purchases.items)
-- ---------------------------------------------------------------------
CREATE TEMP TABLE stg_purchase_lines ON COMMIT DROP AS
SELECT x.*,
       CASE
           WHEN x.source_row_id NOT IN (SELECT source_row_id FROM silver.purchases)
                                                   THEN 'parent purchase rejected or older duplicate'
           WHEN x.qty IS NULL OR x.qty <= 0        THEN 'qty missing or <= 0'
           WHEN x.unit_cost IS NULL OR x.unit_cost < 0 THEN 'unit cost missing or negative'
       END AS reject_reason
FROM (
    SELECT l.parent_row_id                     AS source_row_id,
           l.parent_id                         AS purchase_id,
           l.line_no::int                      AS line_no,
           silver.clean_text(l.product_id)     AS product_id,
           silver.clean_text(l.name)           AS product_name,
           silver.norm_name(l.name)            AS product_name_norm,
           silver.to_num(l.qty)                AS qty,
           silver.to_num(l.unit_cost)          AS unit_cost,
           silver.to_num(l.unit_price)         AS planned_sale_price,
           COALESCE(silver.to_num(l.line_total),
                    silver.to_num(l.qty) * silver.to_num(l.unit_cost)) AS line_total
    FROM explore.supplier_purchases__items l
) x;

INSERT INTO audit.quarantine (layer, table_name, record_id, source_row_id, reason)
SELECT 'silver', 'purchase_lines', purchase_id || '#' || line_no, source_row_id, reject_reason
FROM stg_purchase_lines WHERE reject_reason IS NOT NULL;

DROP TABLE IF EXISTS silver.purchase_lines CASCADE;
CREATE TABLE silver.purchase_lines AS
SELECT * FROM stg_purchase_lines WHERE reject_reason IS NULL;
ALTER TABLE silver.purchase_lines DROP COLUMN reject_reason;
ALTER TABLE silver.purchase_lines ADD PRIMARY KEY (purchase_id, line_no);


-- ---------------------------------------------------------------------
-- PAYMENTS MADE ON SUPPLIER PURCHASES (from supplier_purchases.payments)
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS silver.purchase_payments CASCADE;
CREATE TABLE silver.purchase_payments AS
SELECT p.parent_row_id                         AS source_row_id,
       p.parent_id                             AS purchase_id,
       p.line_no::int                          AS payment_no,
       silver.clean_text(p.id)                 AS payment_id,
       silver.to_ts(p.date)                    AS paid_at,
       silver.to_num(p.amount)                 AS amount,
       silver.norm_method(p.method)            AS method,
       silver.clean_text(p.receipt_number)     AS receipt_number,
       silver.clean_text(p.source)             AS source
FROM explore.supplier_purchases__payments p
WHERE p.parent_row_id IN (SELECT source_row_id FROM silver.purchases)
  AND silver.to_num(p.amount) IS NOT NULL;


-- ---------------------------------------------------------------------
-- LEDGER: money movements with suppliers / importers -> silver.ledger
-- ---------------------------------------------------------------------
CREATE TEMP TABLE stg_ledger ON COMMIT DROP AS
SELECT s.*,
       CASE
           WHEN entry_id IS NULL THEN 'missing ledger id'
           WHEN rn > 1           THEN 'duplicate ledger id (older version)'
           WHEN amount IS NULL   THEN 'amount is missing or not a number'
           WHEN entry_ts IS NULL THEN 'invalid or missing date'
       END AS reject_reason
FROM (
    SELECT l._row_id                                 AS source_row_id,
           silver.clean_text(l.id)                   AS entry_id,
           COALESCE(silver.to_ts(l.date), silver.to_ts(l.recorded_at),
                    silver.to_ts(l.created_at))      AS entry_ts,
           silver.to_ts(l.created_at)                AS created_at,
           silver.clean_text(l.kind)                 AS kind,           -- settlement | manual_balance | return_balance
           silver.norm_method(l.method)              AS method,
           silver.clean_text(l.party_type)           AS party_type,     -- supplier | importer
           silver.clean_text(l.party_id)             AS party_id,
           silver.clean_text(l.party_name)           AS party_name,
           silver.clean_text(l.invoice_id)           AS invoice_id,
           silver.clean_text(l.source)               AS source,
           silver.clean_text(l.source_id)            AS source_id,
           silver.to_num(l.amount)                   AS amount,
           silver.to_num(l.treasury_effect)          AS treasury_effect,
           silver.clean_text(l.receipt_number)       AS receipt_number,
           silver.clean_text(l.branch_id)            AS branch_id,
           row_number() OVER (PARTITION BY silver.clean_text(l.id)
                              ORDER BY silver.to_ts(l.updated_at) DESC NULLS LAST,
                                       l._row_id DESC) AS rn
    FROM explore.ledger l
) s;

INSERT INTO audit.quarantine (layer, table_name, record_id, source_row_id, reason)
SELECT 'silver', 'ledger', entry_id, source_row_id, reject_reason
FROM stg_ledger WHERE reject_reason IS NOT NULL;

DROP TABLE IF EXISTS silver.ledger CASCADE;
CREATE TABLE silver.ledger AS
SELECT *, entry_ts::date AS entry_date
FROM stg_ledger WHERE reject_reason IS NULL;
ALTER TABLE silver.ledger DROP COLUMN rn, DROP COLUMN reject_reason;
ALTER TABLE silver.ledger ADD PRIMARY KEY (entry_id);


-- ---------------------------------------------------------------------
-- INVENTORY MOVEMENTS + CURRENT BALANCES
-- ---------------------------------------------------------------------
CREATE TEMP TABLE stg_movements ON COMMIT DROP AS
SELECT s.*,
       CASE
           WHEN movement_id IS NULL THEN 'missing movement id'
           WHEN rn > 1              THEN 'duplicate movement id (older version)'
           WHEN product_id IS NULL  THEN 'missing product id'
           WHEN delta IS NULL       THEN 'delta is missing or not a number'
       END AS reject_reason
FROM (
    SELECT m._row_id                          AS source_row_id,
           silver.clean_text(m.id)            AS movement_id,
           silver.to_ts(m.created_at)         AS movement_ts,
           silver.clean_text(m.type)          AS movement_type,   -- supplier_purchase | edit_purchase | delete_party_reversal
           silver.clean_text(m.product_id)    AS product_id,
           silver.clean_text(m.location_id)   AS location_id,
           silver.to_num(m.delta)             AS delta,           -- + stock in, - stock out
           silver.to_num(m.after_qty)         AS after_qty,       -- balance after this movement
           silver.clean_text(m.reference)     AS reference,
           row_number() OVER (PARTITION BY silver.clean_text(m.id) ORDER BY m._row_id DESC) AS rn
    FROM explore.inventory_movements m
) s;

INSERT INTO audit.quarantine (layer, table_name, record_id, source_row_id, reason)
SELECT 'silver', 'inventory_movements', movement_id, source_row_id, reject_reason
FROM stg_movements WHERE reject_reason IS NOT NULL;

DROP TABLE IF EXISTS silver.inventory_movements CASCADE;
CREATE TABLE silver.inventory_movements AS
SELECT * FROM stg_movements WHERE reject_reason IS NULL;
ALTER TABLE silver.inventory_movements DROP COLUMN rn, DROP COLUMN reject_reason;
ALTER TABLE silver.inventory_movements ADD PRIMARY KEY (movement_id);

DROP TABLE IF EXISTS silver.inventory_balances CASCADE;
CREATE TABLE silver.inventory_balances AS
SELECT DISTINCT ON (silver.clean_text(product_id), silver.clean_text(location_id))
       silver.clean_text(product_id)    AS product_id,
       silver.clean_text(location_id)   AS location_id,
       silver.to_num(qty)               AS qty_on_hand,
       silver.to_ts(updated_at)         AS updated_at,
       _row_id                          AS source_row_id
FROM explore.inventory_balances
WHERE silver.clean_text(product_id) IS NOT NULL
ORDER BY silver.clean_text(product_id), silver.clean_text(location_id),
         silver.to_ts(updated_at) DESC NULLS LAST, _row_id DESC;


-- ---------------------------------------------------------------------
-- EXPENSES
-- ---------------------------------------------------------------------
CREATE TEMP TABLE stg_expenses ON COMMIT DROP AS
SELECT s.*,
       CASE
           WHEN expense_id IS NULL           THEN 'missing expense id'
           WHEN rn > 1                       THEN 'duplicate expense id (older version)'
           WHEN amount IS NULL OR amount <= 0 THEN 'amount missing or <= 0'
           WHEN expense_ts IS NULL           THEN 'invalid or missing date'
       END AS reject_reason
FROM (
    SELECT e._row_id                           AS source_row_id,
           silver.clean_text(e.id)             AS expense_id,
           silver.to_ts(e.created_at)          AS expense_ts,
           silver.to_num(e.amount)             AS amount,
           silver.clean_text(e.reason)         AS reason,
           silver.clean_text(e.notes)          AS notes,
           silver.norm_method(e.payment_method) AS method,
           row_number() OVER (PARTITION BY silver.clean_text(e.id)
                              ORDER BY silver.to_ts(e.updated_at) DESC NULLS LAST,
                                       e._row_id DESC) AS rn
    FROM explore.expenses e
) s;

INSERT INTO audit.quarantine (layer, table_name, record_id, source_row_id, reason)
SELECT 'silver', 'expenses', expense_id, source_row_id, reject_reason
FROM stg_expenses WHERE reject_reason IS NOT NULL;

DROP TABLE IF EXISTS silver.expenses CASCADE;
CREATE TABLE silver.expenses AS
SELECT *, expense_ts::date AS expense_date
FROM stg_expenses WHERE reject_reason IS NULL;
ALTER TABLE silver.expenses DROP COLUMN rn, DROP COLUMN reject_reason;
ALTER TABLE silver.expenses ADD PRIMARY KEY (expense_id);


-- ---------------------------------------------------------------------
-- APPROVALS: manual products / price overrides waiting for approval.
-- Read from bronze directly (the record has its own nested "payload" object).
-- The invoice number is extracted from the free-text "detail" when invoiceId is empty.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS silver.approvals CASCADE;
CREATE TABLE silver.approvals AS
SELECT b._row_id                                               AS source_row_id,
       silver.clean_text(r ->> 'id')                           AS approval_id,
       silver.clean_text(r ->> 'type')                         AS approval_type,
       silver.clean_text(r ->> 'status')                       AS status,
       silver.to_ts(r ->> 'createdAt')                         AS requested_at,
       silver.clean_text(r ->> 'invoiceId')                    AS invoice_id,
       substring(r ->> 'detail' FROM 'INV-[0-9]+-[0-9]+')      AS invoice_number,
       silver.clean_text(r -> 'payload' ->> 'productId')       AS product_id,
       silver.clean_text(r -> 'payload' ->> 'name')            AS product_name,
       silver.norm_name(r -> 'payload' ->> 'name')             AS product_name_norm,
       silver.to_num(r -> 'payload' ->> 'qty')                 AS qty,
       silver.to_num(r -> 'payload' ->> 'unitPrice')           AS unit_price,
       silver.to_num(r -> 'payload' ->> 'originalPrice')       AS original_price,
       NULLIF(silver.to_num(r -> 'payload' ->> 'costPrice'), 0) AS cost_price,
       silver.to_num(r -> 'payload' ->> 'lineTotal')           AS line_total,
       silver.to_bool(r -> 'payload' ->> 'manual')             AS is_manual,
       silver.clean_text(r -> 'payload' ->> 'priceOverrideReason') AS price_override_reason
FROM bronze.approvals b, LATERAL (SELECT b.payload AS r) x;


-- ---------------------------------------------------------------------
-- RETURNS (header) + RETURNED ITEMS
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS silver.returns CASCADE;
CREATE TABLE silver.returns AS
SELECT DISTINCT ON (silver.clean_text(id))
       silver.clean_text(id)                        AS return_id,
       COALESCE(silver.to_ts(date), silver.to_ts(created_at)) AS return_ts,
       silver.clean_text(invoice_id)                AS invoice_id,
       silver.clean_text(invoice_number)            AS invoice_number,
       silver.clean_text(customer_id)               AS customer_id,
       silver.clean_text(branch_id)                 AS branch_id,
       silver.clean_text(type)                      AS return_type,
       silver.clean_text(reason)                    AS reason,
       silver.norm_method(payment_method)           AS method,
       silver.to_num(returned_value)                AS returned_value,
       silver.to_num(returned_cost)                 AS returned_cost,
       silver.to_num(replacement_value)             AS replacement_value,
       silver.to_num(replacement_cost)              AS replacement_cost,
       silver.to_num(difference)                    AS difference,
       silver.to_num(cash_amount)                   AS cash_amount,
       silver.to_num(cash_effect)                   AS cash_effect,
       silver.to_num(profit_effect)                 AS profit_effect,
       _row_id                                      AS source_row_id
FROM explore.returns
WHERE silver.clean_text(id) IS NOT NULL
ORDER BY silver.clean_text(id), _row_id DESC;
ALTER TABLE silver.returns ADD PRIMARY KEY (return_id);

DROP TABLE IF EXISTS silver.return_lines CASCADE;
CREATE TABLE silver.return_lines AS
SELECT r.parent_row_id                          AS source_row_id,
       r.parent_id                              AS return_id,
       r.line_no::int                           AS line_no,
       silver.clean_text(r.product_id)          AS product_id,
       silver.clean_text(r.name)                AS product_name,
       silver.to_num(r.qty)                     AS qty,
       silver.to_num(r.unit_price)              AS unit_price,
       NULLIF(silver.to_num(r.cost_price), 0)   AS cost_price,
       COALESCE(silver.to_bool(r.manual), false) AS is_manual,
       silver.to_bool(r.restock)                AS is_restocked
FROM explore.returns__returned_items r
WHERE r.parent_row_id IN (SELECT source_row_id FROM silver.returns);


-- ---------------------------------------------------------------------
-- TREASURY ADDITIONS (cash added to the drawer)
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS silver.treasury_additions CASCADE;
CREATE TABLE silver.treasury_additions AS
SELECT DISTINCT ON (silver.clean_text(id))
       silver.clean_text(id)                AS addition_id,
       silver.to_ts(created_at)             AS added_at,
       silver.to_num(amount)                AS amount,
       silver.clean_text(kind)              AS kind,
       silver.norm_method(payment_method)   AS method,
       silver.clean_text(reason)            AS reason,
       silver.clean_text(branch_id)         AS branch_id,
       _row_id                              AS source_row_id
FROM explore.treasury_additions
WHERE silver.clean_text(id) IS NOT NULL
ORDER BY silver.clean_text(id), _row_id DESC;
ALTER TABLE silver.treasury_additions ADD PRIMARY KEY (addition_id);


-- ---------------------------------------------------------------------
-- USERS: only what analysis needs. password_hash, email, phone, address, age, gender
-- are personal / secret data and are deliberately NOT copied.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS silver.users CASCADE;
CREATE TABLE silver.users AS
SELECT DISTINCT ON (silver.clean_text(id))
       silver.clean_text(id)          AS user_id,
       silver.clean_text(full_name)   AS full_name,
       silver.clean_text(role)        AS role,
       silver.to_bool(active)         AS is_active,
       silver.to_ts(created_at)       AS created_at,
       _row_id                        AS source_row_id
FROM explore.users
WHERE silver.clean_text(id) IS NOT NULL
ORDER BY silver.clean_text(id), _row_id DESC;
ALTER TABLE silver.users ADD PRIMARY KEY (user_id);


-- ---------------------------------------------------------------------
-- SYSTEM LOGS: notifications + audit trail (who did what, when)
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS silver.notifications CASCADE;
CREATE TABLE silver.notifications AS
SELECT DISTINCT ON (silver.clean_text(id))
       silver.clean_text(id)          AS notification_id,
       silver.to_ts(created_at)       AS created_at,
       silver.clean_text(title)       AS title,
       silver.clean_text(detail)      AS detail,
       _row_id                        AS source_row_id
FROM explore.notifications
WHERE silver.clean_text(id) IS NOT NULL
ORDER BY silver.clean_text(id), _row_id DESC;
ALTER TABLE silver.notifications ADD PRIMARY KEY (notification_id);

DROP TABLE IF EXISTS silver.audit_log CASCADE;
CREATE TABLE silver.audit_log AS
SELECT DISTINCT ON (silver.clean_text(id))
       silver.clean_text(id)          AS event_id,
       silver.to_ts(created_at)       AS event_ts,
       silver.clean_text(action)      AS action,
       silver.clean_text(entity)      AS entity,
       silver.clean_text(a."user")    AS user_name,     -- "user" is a reserved word, so it is quoted
       silver.clean_text(detail)      AS detail,
       _row_id                        AS source_row_id
FROM explore.audit a
WHERE silver.clean_text(id) IS NOT NULL
ORDER BY silver.clean_text(id), _row_id DESC;
ALTER TABLE silver.audit_log ADD PRIMARY KEY (event_id);


-- ---------------------------------------------------------------------
-- SETTINGS (no "id" in this store: the setting "key" identifies each row)
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS silver.settings CASCADE;
CREATE TABLE silver.settings AS
SELECT silver.clean_text(s."key")     AS setting_key,
       silver.clean_text(s.name)      AS name,
       silver.to_bool(s.enabled)      AS is_enabled,
       silver.to_ts(s.updated_at)     AS updated_at,
       s._row_id                      AS source_row_id
FROM explore.settings s;


-- ---------------------------------------------------------------------
-- EMPTY STORES (no records in the source yet).
-- A generic table is created for each so that downstream code always finds it.
-- When data arrives, it lands here automatically; explicit rules can be added later.
-- ---------------------------------------------------------------------
DO $$
DECLARE
    t record;
    n bigint;
BEGIN
    FOR t IN SELECT table_name FROM information_schema.tables
             WHERE table_schema = 'bronze' AND table_type = 'BASE TABLE'
    LOOP
        EXECUTE format('SELECT count(*) FROM bronze.%I', t.table_name) INTO n;
        IF n = 0 THEN
            EXECUTE format('DROP TABLE IF EXISTS silver.%I CASCADE', t.table_name);
            EXECUTE format($q$
                CREATE TABLE silver.%1$I AS
                SELECT silver.clean_text(payload ->> 'id')     AS record_id,
                       silver.to_ts(payload ->> 'createdAt')   AS created_at,
                       payload                                 AS record,
                       _row_id                                 AS source_row_id
                FROM bronze.%1$I
            $q$, t.table_name);
            RAISE NOTICE 'empty source -> generic table silver.%', t.table_name;
        END IF;
    END LOOP;
END $$;


-- ---------------------------------------------------------------------
-- SOURCE CATALOG: all 25 source stores, how many rows, where they went in silver.
-- This is the "Source Mapping" deliverable of phase 1, generated from the data itself.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS audit.source_catalog;
CREATE TABLE audit.source_catalog (
    source_table  TEXT PRIMARY KEY,
    source_rows   BIGINT,
    silver_tables TEXT,
    status        TEXT
);

DO $$
DECLARE
    t record;
    n bigint;
BEGIN
    FOR t IN SELECT table_name FROM information_schema.tables
             WHERE table_schema = 'bronze' AND table_type = 'BASE TABLE'
    LOOP
        EXECUTE format('SELECT count(*) FROM bronze.%I', t.table_name) INTO n;
        INSERT INTO audit.source_catalog VALUES (t.table_name, n, NULL, NULL);
    END LOOP;
END $$;

UPDATE audit.source_catalog c
SET silver_tables = m.silver_tables
FROM (VALUES
    ('branches',            'branches'),
    ('customers',           'customers'),
    ('suppliers',           'suppliers'),
    ('products',            'products'),
    ('sales',               'sales_reps, sales_targets'),
    ('invoices',            'invoices, invoice_lines, invoice_payments'),
    ('supplier_purchases',  'purchases, purchase_lines, purchase_payments'),
    ('ledger',              'ledger'),
    ('inventory_movements', 'inventory_movements'),
    ('inventory_balances',  'inventory_balances'),
    ('expenses',            'expenses'),
    ('approvals',           'approvals'),
    ('returns',             'returns, return_lines'),
    ('treasury_additions',  'treasury_additions'),
    ('users',               'users (no password / personal data)'),
    ('notifications',       'notifications'),
    ('audit',               'audit_log'),
    ('settings',            'settings')
) AS m(source_table, silver_tables)
WHERE c.source_table = m.source_table;

UPDATE audit.source_catalog
SET silver_tables = COALESCE(silver_tables, source_table || ' (generic)'),
    status = CASE
                 WHEN source_rows = 0  THEN 'empty in source'
                 WHEN source_rows < 10 THEN 'too small for analysis'
                 ELSE 'used for analysis'
             END;

-- ---------------------------------------------------------------------
-- Done: commit everything at once
-- ---------------------------------------------------------------------
COMMIT;

ANALYZE;   -- refresh planner statistics (and the row counts below)

SELECT table_name, count(*) AS rows FROM (
    SELECT 'branches' table_name FROM silver.branches UNION ALL
    SELECT 'customers' FROM silver.customers UNION ALL
    SELECT 'suppliers' FROM silver.suppliers UNION ALL
    SELECT 'products' FROM silver.products UNION ALL
    SELECT 'sales_reps' FROM silver.sales_reps UNION ALL
    SELECT 'sales_targets' FROM silver.sales_targets UNION ALL
    SELECT 'invoices' FROM silver.invoices UNION ALL
    SELECT 'invoice_lines' FROM silver.invoice_lines UNION ALL
    SELECT 'invoice_payments' FROM silver.invoice_payments UNION ALL
    SELECT 'purchases' FROM silver.purchases UNION ALL
    SELECT 'purchase_lines' FROM silver.purchase_lines UNION ALL
    SELECT 'purchase_payments' FROM silver.purchase_payments UNION ALL
    SELECT 'ledger' FROM silver.ledger UNION ALL
    SELECT 'inventory_movements' FROM silver.inventory_movements UNION ALL
    SELECT 'inventory_balances' FROM silver.inventory_balances UNION ALL
    SELECT 'expenses' FROM silver.expenses UNION ALL
    SELECT 'approvals' FROM silver.approvals UNION ALL
    SELECT 'returns' FROM silver.returns UNION ALL
    SELECT 'return_lines' FROM silver.return_lines UNION ALL
    SELECT 'treasury_additions' FROM silver.treasury_additions UNION ALL
    SELECT 'users' FROM silver.users UNION ALL
    SELECT 'notifications' FROM silver.notifications UNION ALL
    SELECT 'audit_log' FROM silver.audit_log UNION ALL
    SELECT 'settings' FROM silver.settings
) t GROUP BY table_name ORDER BY table_name;

-- All 25 source stores and where they went
SELECT * FROM audit.source_catalog ORDER BY source_rows DESC, source_table;

SELECT table_name, reason, count(*) AS rows
FROM audit.quarantine WHERE layer = 'silver'
GROUP BY table_name, reason ORDER BY table_name, rows DESC;