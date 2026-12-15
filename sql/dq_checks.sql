-- =====================================================================
-- dq_checks.sql
-- Data Quality checks: every rule is measured and stored with a timestamp,
-- so quality can be tracked run after run (and shown on the dashboard).
--
-- Input : silver.* and gold.* tables
-- Output: audit.dq_results (one row per check per run) + the results of this run
-- Severity: critical = numbers are wrong | warning = numbers are incomplete | info = business signal
-- =====================================================================
CREATE TABLE IF NOT EXISTS audit.dq_results (
    run_id       TIMESTAMPTZ NOT NULL,
    check_name   TEXT        NOT NULL,
    table_name   TEXT        NOT NULL,
    severity     TEXT        NOT NULL,
    failed_rows  BIGINT      NOT NULL,
    total_rows   BIGINT      NOT NULL,
    fail_pct     NUMERIC,
    description  TEXT
);

WITH run AS (SELECT now() AS run_id),
checks (check_name, table_name, severity, failed_rows, total_rows, description) AS (

    -- ---------- integrity: do the numbers add up? ----------
    SELECT 'invoice_total_matches_lines', 'invoices', 'critical',
           (SELECT count(*) FROM silver.invoices i
              JOIN (SELECT invoice_id, sum(line_total) s FROM silver.invoice_lines GROUP BY 1) l USING (invoice_id)
             WHERE abs(COALESCE(i.subtotal, l.s) - l.s) > 1),
           (SELECT count(*) FROM silver.invoices),
           'Invoice subtotal differs from the sum of its lines by more than 1 EGP'
    UNION ALL
    SELECT 'invoice_without_lines', 'invoices', 'critical',
           (SELECT count(*) FROM silver.invoices i
             WHERE NOT EXISTS (SELECT 1 FROM silver.invoice_lines l WHERE l.invoice_id = i.invoice_id)),
           (SELECT count(*) FROM silver.invoices),
           'Invoice has no item lines'
    UNION ALL
    SELECT 'invoice_overpaid', 'invoice_payments', 'warning',
           (SELECT count(*) FROM silver.invoices i
              JOIN (SELECT invoice_id, sum(amount) paid FROM silver.invoice_payments GROUP BY 1) p USING (invoice_id)
             WHERE p.paid > i.total + 1),
           (SELECT count(*) FROM silver.invoices),
           'Payments recorded on the invoice exceed its total'

    -- ---------- referential integrity: do ids point to real records? ----------
    UNION ALL
    SELECT 'sales_line_product_not_in_catalog', 'invoice_lines', 'warning',
           (SELECT count(*) FROM silver.invoice_lines l
             WHERE l.product_id IS NOT NULL
               AND NOT EXISTS (SELECT 1 FROM silver.products p WHERE p.product_id = l.product_id)),
           (SELECT count(*) FROM silver.invoice_lines),
           'Line has a product id that does not exist in products'
    UNION ALL
    SELECT 'invoice_customer_not_found', 'invoices', 'warning',
           (SELECT count(*) FROM silver.invoices i
             WHERE i.customer_id IS NOT NULL
               AND NOT EXISTS (SELECT 1 FROM silver.customers c WHERE c.customer_id = i.customer_id)),
           (SELECT count(*) FROM silver.invoices),
           'Invoice customer id does not exist in customers'
    UNION ALL
    SELECT 'purchase_supplier_not_found', 'purchases', 'warning',
           (SELECT count(*) FROM silver.purchases p
             WHERE p.supplier_id IS NOT NULL
               AND NOT EXISTS (SELECT 1 FROM silver.suppliers s WHERE s.supplier_id = p.supplier_id)),
           (SELECT count(*) FROM silver.purchases),
           'Purchase supplier id does not exist in suppliers'

    -- ---------- completeness: can we trust profit and stock? ----------
    UNION ALL
    SELECT 'sales_line_without_cost', 'invoice_lines', 'warning',
           (SELECT count(*) FROM silver.invoice_lines WHERE NOT has_cost),
           (SELECT count(*) FROM silver.invoice_lines),
           'Cost price is 0 or missing -> profit cannot be calculated for these lines'
    UNION ALL
    SELECT 'product_without_cost', 'products', 'warning',
           (SELECT count(*) FROM silver.products WHERE COALESCE(cost_price, 0) = 0),
           (SELECT count(*) FROM silver.products),
           'Catalog product has no cost price'
    UNION ALL
    SELECT 'stock_balance_vs_last_movement', 'inventory_balances', 'critical',
           (SELECT count(*) FROM silver.inventory_balances b
              JOIN (SELECT DISTINCT ON (product_id, location_id) product_id, location_id, after_qty
                      FROM silver.inventory_movements
                     ORDER BY product_id, location_id, movement_ts DESC NULLS LAST) m
                USING (product_id, location_id)
             WHERE b.qty_on_hand IS DISTINCT FROM m.after_qty),
           (SELECT count(*) FROM silver.inventory_balances),
           'Current stock differs from the balance after the last recorded movement'
    UNION ALL
    SELECT 'sold_products_without_stock_movement', 'inventory_movements', 'critical',
           (SELECT count(DISTINCT l.product_id) FROM silver.invoice_lines l
             WHERE l.product_id IS NOT NULL
               AND NOT EXISTS (SELECT 1 FROM silver.inventory_movements m
                                WHERE m.product_id = l.product_id AND m.delta < 0)),
           (SELECT count(DISTINCT product_id) FROM silver.invoice_lines WHERE product_id IS NOT NULL),
           'Product was sold but stock never went down -> sales are not deducted from inventory'
    UNION ALL
    SELECT 'negative_stock', 'inventory_balances', 'critical',
           (SELECT count(*) FROM silver.inventory_balances WHERE qty_on_hand < 0),
           (SELECT count(*) FROM silver.inventory_balances),
           'Stock on hand is below zero'

    -- ---------- consistency: duplicates hidden behind different spelling ----------
    UNION ALL
    SELECT 'duplicate_customer_names', 'customers', 'warning',
           (SELECT COALESCE(sum(n - 1), 0) FROM (SELECT count(*) n FROM silver.customers
                 WHERE customer_name_norm IS NOT NULL GROUP BY customer_name_norm HAVING count(*) > 1) d),
           (SELECT count(*) FROM silver.customers),
           'Customers whose normalized Arabic name matches another customer'
    UNION ALL
    SELECT 'duplicate_product_names', 'products', 'warning',
           (SELECT COALESCE(sum(n - 1), 0) FROM (SELECT count(*) n FROM silver.products
                 WHERE product_name_norm IS NOT NULL GROUP BY product_name_norm HAVING count(*) > 1) d),
           (SELECT count(*) FROM silver.products),
           'Products whose normalized name matches another product'

    -- ---------- business process signals ----------
    UNION ALL
    SELECT 'manual_product_lines', 'invoice_lines', 'info',
           (SELECT count(*) FROM silver.invoice_lines WHERE is_manual),
           (SELECT count(*) FROM silver.invoice_lines),
           'Lines sold as a hand-typed product (not from the catalog)'
    UNION ALL
    SELECT 'price_overridden_lines', 'invoice_lines', 'info',
           (SELECT count(*) FROM silver.invoice_lines WHERE is_price_overridden),
           (SELECT count(*) FROM silver.invoice_lines),
           'Lines where the cashier changed the original price'
    UNION ALL
    SELECT 'pending_approvals', 'approvals', 'info',
           (SELECT count(*) FROM silver.approvals WHERE status = 'pending'),
           (SELECT count(*) FROM silver.approvals),
           'Approval requests never approved or rejected'
    UNION ALL
    SELECT 'walk_in_invoices', 'invoices', 'info',
           (SELECT count(*) FROM silver.invoices WHERE customer_id IS NULL),
           (SELECT count(*) FROM silver.invoices),
           'Invoices without a customer id (cannot be used for customer analytics)'
    UNION ALL
    SELECT 'quarantined_rows', 'all', 'warning',
           (SELECT count(*) FROM audit.quarantine WHERE layer = 'silver'),
           (SELECT count(*) FROM audit.quarantine WHERE layer = 'silver')
             + (SELECT count(*) FROM silver.invoices) + (SELECT count(*) FROM silver.invoice_lines)
             + (SELECT count(*) FROM silver.purchases) + (SELECT count(*) FROM silver.purchase_lines)
             + (SELECT count(*) FROM silver.ledger) + (SELECT count(*) FROM silver.inventory_movements)
             + (SELECT count(*) FROM silver.expenses),
           'Rows rejected during the silver build (see audit.quarantine)'
)
INSERT INTO audit.dq_results
SELECT run.run_id, c.check_name, c.table_name, c.severity, c.failed_rows, c.total_rows,
       round(100.0 * c.failed_rows / NULLIF(c.total_rows, 0), 1), c.description
FROM checks c, run;

-- Results of this run, worst first
SELECT check_name, severity, failed_rows, total_rows, fail_pct || '%' AS fail_pct
FROM audit.dq_results
WHERE run_id = (SELECT max(run_id) FROM audit.dq_results)
ORDER BY CASE severity WHEN 'critical' THEN 1 WHEN 'warning' THEN 2 ELSE 3 END, fail_pct DESC;