-- =====================================================================
-- 01_silver_functions.sql
-- Reusable cleaning functions used by the silver build.
-- Input : text values coming from the explore views (everything is text there)
-- Output: typed + standardized values (numeric, boolean, timestamp, clean text)
-- Safe to re-run (CREATE OR REPLACE).
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS silver;
CREATE SCHEMA IF NOT EXISTS audit;

-- Trim, collapse repeated spaces, and turn "" into NULL
CREATE OR REPLACE FUNCTION silver.clean_text(v text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT NULLIF(regexp_replace(btrim(v), '\s+', ' ', 'g'), '')
$$;

-- Text -> number. Anything that is not a valid number becomes NULL (never crashes)
CREATE OR REPLACE FUNCTION silver.to_num(v text) RETURNS numeric
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN replace(btrim(v), ',', '') ~ '^-?[0-9]+(\.[0-9]+)?$'
                THEN replace(btrim(v), ',', '')::numeric END
$$;

-- Text -> boolean ("true"/"1" -> true, "false"/"0" -> false, else NULL)
CREATE OR REPLACE FUNCTION silver.to_bool(v text) RETURNS boolean
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE lower(btrim(v)) WHEN 'true' THEN true  WHEN '1' THEN true
                                WHEN 'false' THEN false WHEN '0' THEN false END
$$;

-- Text -> local Cairo timestamp.
-- "2026-11-09T18:35:08.165Z" is UTC -> converted to Cairo time (so late-night sales stay on the right day)
-- "2026-11-09" -> midnight, 13-digit epoch milliseconds are supported too. Invalid -> NULL.
CREATE OR REPLACE FUNCTION silver.to_ts(v text) RETURNS timestamp
LANGUAGE plpgsql STABLE AS $$
BEGIN
    v := btrim(v);
    IF v ~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}' THEN
        IF v ~ '(Z|[+-]\d{2}:?\d{2})$' THEN
            RETURN v::timestamptz AT TIME ZONE 'Africa/Cairo';
        END IF;
        RETURN v::timestamp;
    ELSIF v ~ '^\d{4}-\d{2}-\d{2}$' THEN
        RETURN v::date::timestamp;
    ELSIF v ~ '^\d{13}$' THEN
        RETURN to_timestamp(v::bigint / 1000.0) AT TIME ZONE 'Africa/Cairo';
    END IF;
    RETURN NULL;
EXCEPTION WHEN others THEN
    RETURN NULL;                       -- e.g. "2026-02-30" -> NULL instead of an error
END $$;

-- Arabic-aware name key for matching duplicates:
-- removes tashkeel/tatweel, unifies أ/إ/آ/ٱ -> ا, ة -> ه, ى -> ي, lowercases English, collapses spaces
CREATE OR REPLACE FUNCTION silver.norm_name(v text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT NULLIF(regexp_replace(
               translate(
                   regexp_replace(lower(btrim(v)), '[\u064B-\u0652\u0640]', '', 'g'),
                   'أإآٱةى', 'ااااهي'),
               '\s+', ' ', 'g'), '')
$$;

-- Payment method -> one English code (كاش -> cash, محفظة -> wallet, ...)
CREATE OR REPLACE FUNCTION silver.norm_method(v text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN silver.clean_text(v) IS NULL           THEN NULL
        WHEN v ~* '(كاش|نقد|cash)'                  THEN 'cash'
        WHEN v ~* 'insta'                           THEN 'instapay'
        WHEN v ~* '(محفظ|wallet|فودافون|vodafone)'  THEN 'wallet'
        WHEN v ~* '(فيزا|visa|card|بطاق)'           THEN 'card'
        WHEN v ~* '(تحويل|transfer|bank|بنك)'       THEN 'bank_transfer'
        ELSE lower(silver.clean_text(v))
    END
$$;

-- Phone -> digits only ("010 1234-5678" -> "01012345678")
CREATE OR REPLACE FUNCTION silver.clean_phone(v text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT NULLIF(regexp_replace(coalesce(v, ''), '\D', '', 'g'), '')
$$;

-- Rows that fail a quality rule are kept here with the reason (nothing is silently deleted)
CREATE TABLE IF NOT EXISTS audit.quarantine (
    id            BIGSERIAL PRIMARY KEY,
    layer         TEXT        NOT NULL,     -- 'silver'
    table_name    TEXT        NOT NULL,     -- target table the row was meant for
    record_id     TEXT,                     -- business id of the row (if any)
    source_row_id BIGINT,                   -- bronze._row_id -> lineage back to the raw record
    reason        TEXT        NOT NULL,     -- which rule failed
    detected_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);