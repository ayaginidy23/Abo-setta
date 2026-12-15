-- =====================================================================
-- create_explore_views.sql
-- One readable view per bronze table, so the JSON can be read like normal SQL tables.
--   * every top-level key            -> its own column      (branchId     -> branch_id)
--   * keys inside a nested object    -> "parent_child" cols (payload.qty  -> payload_qty)
--   * arrays (lists inside a record) -> stay as JSON text in one column (handled later)
-- Read-only, no cleaning: values are shown as text exactly as stored.
-- Safe to re-run any time (e.g. after a new load).
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS explore;

-- Helper: camelCase -> snake_case  ("unitPrice" -> "unit_price")
CREATE OR REPLACE FUNCTION explore.snake(txt text) RETURNS text
LANGUAGE sql IMMUTABLE AS $f$
    SELECT lower(regexp_replace(txt, '([a-z0-9])([A-Z])', '\1_\2', 'g'))
$f$;

DO $$
DECLARE
    t    record;   -- one bronze table
    cols text;     -- SELECT list generated for that table
BEGIN
    FOR t IN SELECT table_name FROM information_schema.tables WHERE table_schema = 'bronze'
    LOOP
        EXECUTE format($q$
            WITH kv AS (                                   -- every key/value of every record
                SELECT e.key AS k, e.value AS v
                FROM bronze.%I b, jsonb_each(b.payload) e
            ),
            top AS (                                       -- is this key a nested object?
                SELECT k, bool_or(jsonb_typeof(v) = 'object') AS is_obj
                FROM kv GROUP BY k
            ),
            sub AS (                                       -- keys inside nested objects
                SELECT DISTINCT kv.k, s AS sk
                FROM kv, jsonb_object_keys(
                        CASE WHEN jsonb_typeof(kv.v) = 'object' THEN kv.v ELSE '{}'::jsonb END) s
            ),
            items AS (
                SELECT k, NULL::text AS sk FROM top WHERE NOT is_obj
                UNION ALL
                SELECT k, sk FROM sub
            )
            SELECT string_agg(
                     CASE WHEN sk IS NULL
                          THEN format('payload ->> %%L AS %%I', k, explore.snake(k))
                          ELSE format('payload -> %%L ->> %%L AS %%I', k, sk,
                                      explore.snake(k) || '_' || explore.snake(sk))
                     END,
                     ', ' ORDER BY (k <> 'id'), k, sk)
            FROM items
        $q$, t.table_name)
        INTO cols;

        IF cols IS NOT NULL THEN                       -- empty tables are skipped
            EXECUTE format('DROP VIEW IF EXISTS explore.%I', t.table_name);
            EXECUTE format('CREATE VIEW explore.%I AS SELECT _row_id, %s FROM bronze.%I',
                           t.table_name, cols, t.table_name);
            RAISE NOTICE 'view created: explore.%', t.table_name;
        END IF;
    END LOOP;
END $$;