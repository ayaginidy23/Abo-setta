-- checks.sql : quick checks that show only names, types and counts (no real values)

-- 1) Columns of the child views (items, payments, ...)
SELECT table_name, string_agg(column_name, ', ' ORDER BY ordinal_position) AS columns
FROM information_schema.columns
WHERE table_schema = 'explore' AND table_name LIKE '%\_\_%'
GROUP BY table_name;

-- 2) Kinds of money movements in the ledger
SELECT kind, method, party_type, source, count(*)
FROM explore.ledger
GROUP BY 1, 2, 3, 4
ORDER BY count(*) DESC;

-- 3) Kinds of stock movements
SELECT type, count(*), min(delta::numeric) AS min_delta, max(delta::numeric) AS max_delta
FROM explore.inventory_movements
GROUP BY type;