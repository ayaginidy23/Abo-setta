-- =====================================================================
-- create_explore_child_views.sql
-- Lists INSIDE a record (e.g. invoices.items, invoices.payments) become their own views:
--   explore.invoices__items     -> one row per item, linked to the parent by parent_id
--   explore.invoices__payments  -> one row per payment
-- Keys inside each list element become columns (one nested level is flattened too).
-- Lists of plain values (e.g. ["010...", "011..."]) are skipped: they stay as JSON text.
-- Read-only, safe to re-run.
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS explore;

CREATE OR REPLACE FUNCTION explore.snake(txt text) RETURNS text
LANGUAGE sql IMMUTABLE AS $f$
    SELECT lower(regexp_replace(txt, '([a-z0-9])([A-Z])', '\1_\2', 'g'))
$f$;

DO $$
DECLARE
    t    record;   -- one bronze table
    a    record;   -- one array key inside that table, e.g. "items"
    cols text;     -- SELECT list for the child view
    vname text;    -- child view name, e.g. invoices__items
BEGIN
    FOR t IN SELECT table_name FROM information_schema.tables WHERE table_schema = 'bronze'
    LOOP
        -- 1) find keys that hold arrays of OBJECTS in this table
        FOR a IN EXECUTE format($q$
            SELECT DISTINCT e.key AS k
            FROM bronze.%I b, jsonb_each(b.payload) e
            WHERE jsonb_typeof(e.value) = 'array'
              AND jsonb_typeof(e.value -> 0) = 'object'
        $q$, t.table_name)
        LOOP
            -- 2) build columns from the keys of the list elements
            EXECUTE format($q$
                WITH el AS (                                -- every element of every list
                    SELECT x
                    FROM bronze.%1$I b,
                         jsonb_array_elements(
                             CASE WHEN jsonb_typeof(b.payload -> %2$L) = 'array'
                                  THEN b.payload -> %2$L ELSE '[]'::jsonb END) x
                    WHERE jsonb_typeof(x) = 'object'
                ),
                kv  AS (SELECT e.key AS k, e.value AS v FROM el, jsonb_each(el.x) e),
                top AS (SELECT k, bool_or(jsonb_typeof(v) = 'object') AS is_obj FROM kv GROUP BY k),
                sub AS (SELECT DISTINCT kv.k, s AS sk
                        FROM kv, jsonb_object_keys(
                             CASE WHEN jsonb_typeof(kv.v) = 'object' THEN kv.v ELSE '{}'::jsonb END) s),
                items AS (SELECT k, NULL::text AS sk FROM top WHERE NOT is_obj
                          UNION ALL SELECT k, sk FROM sub)
                SELECT string_agg(
                         CASE WHEN sk IS NULL
                              THEN format('x ->> %%L AS %%I', k, explore.snake(k))
                              ELSE format('x -> %%L ->> %%L AS %%I', k, sk,
                                          explore.snake(k) || '_' || explore.snake(sk))
                         END, ', ' ORDER BY k, sk)
                FROM items
            $q$, t.table_name, a.k)
            INTO cols;

            IF cols IS NOT NULL THEN
                vname := t.table_name || '__' || explore.snake(a.k);
                EXECUTE format('DROP VIEW IF EXISTS explore.%I', vname);
                -- parent_id links each child row back to its parent record (e.g. the invoice)
                EXECUTE format($v$
                    CREATE VIEW explore.%1$I AS
                    SELECT b._row_id            AS parent_row_id,
                           b.payload ->> 'id'   AS parent_id,
                           pos                  AS line_no,
                           %2$s
                    FROM bronze.%3$I b,
                         jsonb_array_elements(
                             CASE WHEN jsonb_typeof(b.payload -> %4$L) = 'array'
                                  THEN b.payload -> %4$L ELSE '[]'::jsonb END)
                             WITH ORDINALITY AS arr(x, pos)
                    WHERE jsonb_typeof(x) = 'object'
                $v$, vname, cols, t.table_name, a.k);
                RAISE NOTICE 'child view created: explore.%', vname;
            END IF;
        END LOOP;
    END LOOP;
END $$;