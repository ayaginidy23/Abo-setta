-- Schema for the raw data exactly as it comes from the JSON file
CREATE SCHEMA IF NOT EXISTS bronze;

-- Schema for logs (which file was loaded, how many rows, success/fail)
CREATE SCHEMA IF NOT EXISTS audit;

CREATE TABLE IF NOT EXISTS audit.load_log (
    id           SERIAL PRIMARY KEY,
    source_file  TEXT        NOT NULL,
    target_table TEXT,
    row_count    INT,
    status       TEXT        NOT NULL,
    message      TEXT,
    loaded_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);