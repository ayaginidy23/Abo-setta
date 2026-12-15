-- =====================================================================
-- column_stats.sql
-- For every bronze table and every key: how many rows have a real value, and how many
-- different values exist. Shows NO data values, only counts -> safe to share.
-- Use it to decide which columns to DROP in silver:
--   filled = 0            -> always empty  -> drop
--   distinct_values = 1   -> always same   -> drop (or keep as a constant flag)
-- =====================================================================
DROP TABLE IF EXISTS explore.column_stats;
CREATE TABLE explore.column_stats (
    table_name      text,
    column_name     text,
    total_rows      bigint,
    filled          bigint,     -- not null, not "", not [] and not {}
    fill_pct        numeric,
    distinct_values bigint,
    json_types      text        -- e.g. "string, number" = mixed types
);

DO $$
DECLARE t record;
BEGIN
    FOR t IN SELECT table_name FROM information_schema.tables WHERE table_schema = 'bronze'
    LOOP
        EXECUTE format($q$
            INSERT INTO explore.column_stats
            SELECT %1$L,
                   explore.snake(e.key),
                   (SELECT count(*) FROM bronze.%1$I),
                   count(*) FILTER (WHERE e.value NOT IN ('null'::jsonb, '""'::jsonb, '[]'::jsonb, '{}'::jsonb)),
                   round(100.0 * count(*) FILTER (WHERE e.value NOT IN ('null'::jsonb, '""'::jsonb, '[]'::jsonb, '{}'::jsonb))
                         / (SELECT count(*) FROM bronze.%1$I), 1),
                   count(DISTINCT e.value),
                   string_agg(DISTINCT jsonb_typeof(e.value), ', ')
            FROM bronze.%1$I b, jsonb_each(b.payload) e
            GROUP BY e.key
        $q$, t.table_name);
    END LOOP;
END $$;

-- Columns that are candidates to drop (always empty or always the same value).
-- Tables with only 1 row are excluded: every column there has 1 distinct value by nature.
SELECT table_name, column_name, filled, distinct_values, json_types
FROM explore.column_stats
WHERE (filled = 0 OR distinct_values = 1) AND total_rows > 1
ORDER BY table_name, column_name;