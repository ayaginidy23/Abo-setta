"""
load_json.py - Ingestion step: JSON files -> Postgres bronze layer.

Input : a folder (or one file) containing .json / .jsonl files
Output: one bronze.<table> per detected record list (raw record stored as JSONB)
        + one row per load in audit.load_log (success or failure)
Design: - streams with ijson, so a 2 GB file still uses little RAM (important on 8 GB laptops)
        - idempotent: re-loading the same file replaces its rows, never duplicates them
        - no transformation here on purpose: bronze must be an exact copy of the source
"""
import json
import os
import re
import sys
from decimal import Decimal
from pathlib import Path

import ijson
import psycopg
from psycopg.types.json import Jsonb

BATCH_SIZE = 2000          # rows per INSERT round-trip (small = low memory)
BOM = b"\xef\xbb\xbf"      # Excel/Windows sometimes adds this invisible prefix to UTF-8 files


def clean_name(name: str) -> str:
    """Convert a file or JSON key name into a safe snake_case SQL table name.
    Example: "inventoryMovements" -> "inventory_movements"."""
    name = re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", name)      # camelCase -> camel_Case
    name = re.sub(r"[^a-zA-Z0-9_]", "_", name).lower().strip("_")
    return name if name and not name[0].isdigit() else f"t_{name}"


def to_plain(obj):
    """ijson returns numbers as Decimal; convert them back to int/float so JSONB keeps numeric types."""
    if isinstance(obj, Decimal):
        return int(obj) if obj == obj.to_integral_value() else float(obj)
    if isinstance(obj, dict):
        return {k: to_plain(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [to_plain(v) for v in obj]
    return obj


def open_json(path: Path):
    """Open a file in binary mode and skip the UTF-8 BOM if present (ijson fails on it)."""
    f = open(path, "rb")
    if f.read(3) != BOM:
        f.seek(0)
    return f


def first_char(path: Path) -> str:
    """Return the first non-whitespace character: '[' = array, '{' = object."""
    with open_json(path) as f:
        while True:
            b = f.read(1)
            if not b or not b.isspace():
                return b.decode("utf-8", "ignore")


def find_record_lists(path: Path, max_depth: int = 3) -> list:
    """Find every list of records that is NOT inside another record, by streaming.

    {"orders": [...]}                     -> ["orders"]
    {"db": "x", "stores": {"sales": [...], "products": [...]}}
                                          -> ["stores.sales", "stores.products"]
    Arrays inside a record (e.g. invoice lines) have "item" in their ijson prefix
    ("stores.sales.item.lines"), so they are skipped: they are fields, not tables.
    """
    found = []
    with open_json(path) as f:
        for prefix, event, _ in ijson.parse(f):
            if event == "start_array" and prefix:
                parts = prefix.split(".")
                if "item" not in parts and len(parts) <= max_depth:
                    found.append(prefix)
    return found


def table_names(prefixes: list) -> dict:
    """Map each ijson prefix to a table name: the last part ("stores.sales" -> "sales").
    If two prefixes end the same way, the full path is used to keep names unique."""
    last = [p.split(".")[-1] for p in prefixes]
    return {p: clean_name(l if last.count(l) == 1 else p.replace(".", "_"))
            for p, l in zip(prefixes, last)}


def stream_items(path: Path, ijson_prefix: str):
    """Yield records one by one from the given ijson prefix ("item" = elements of root array)."""
    with open_json(path) as f:
        for rec in ijson.items(f, ijson_prefix):
            yield to_plain(rec)


def iter_tables(path: Path):
    """Detect the file shape and yield (table_name, records_iterator) pairs."""
    base = clean_name(path.stem)

    if path.suffix == ".jsonl":                       # Shape 1: JSON Lines (one record per line)
        def lines():
            with open(path, encoding="utf-8-sig") as f:
                for line in f:
                    if line.strip():
                        yield json.loads(line)
        yield base, lines()
        return

    c = first_char(path)
    if c == "[":                                      # Shape 2: one big array of records
        yield base, stream_items(path, "item")
    elif c == "{":                                    # Shape 3: object holding lists (any depth up to 3)
        prefixes = find_record_lists(path)
        if prefixes:
            for prefix, table in table_names(prefixes).items():
                yield table, stream_items(path, f"{prefix}.item")
        else:                                         # Shape 4: a single object = one record
            yield base, stream_items(path, "")
    else:
        raise ValueError(f"{path.name}: not a JSON array, object, or JSONL file")


def load_file(conn, path: Path):
    """Load every table found in one file into bronze, in its own transaction."""
    for table, records in iter_tables(path):
        full = f"bronze.{table}"
        with conn.cursor() as cur:
            # Generic raw table: 3 metadata columns + the untouched record
            cur.execute(f"""
                CREATE TABLE IF NOT EXISTS {full} (
                    _row_id      BIGSERIAL PRIMARY KEY,
                    _source_file TEXT        NOT NULL,
                    _loaded_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
                    payload      JSONB       NOT NULL
                )""")
            # Idempotency: forget the previous load of this same file first
            cur.execute(f"DELETE FROM {full} WHERE _source_file = %s", (path.name,))

            sql = f"INSERT INTO {full} (_source_file, payload) VALUES (%s, %s)"
            n, batch = 0, []
            for rec in records:
                batch.append((path.name, Jsonb(rec)))
                if len(batch) >= BATCH_SIZE:
                    cur.executemany(sql, batch)
                    n += len(batch)
                    batch = []
            if batch:
                cur.executemany(sql, batch)
                n += len(batch)

            cur.execute(
                "INSERT INTO audit.load_log (source_file, target_table, row_count, status) "
                "VALUES (%s, %s, %s, 'ok')", (path.name, full, n))
        conn.commit()
        print(f"  {path.name} -> {full}: {n:,} rows")


def main():
    target = Path(sys.argv[1] if len(sys.argv) > 1 else "/data")
    files = [target] if target.is_file() else sorted(
        p for p in target.iterdir() if p.suffix.lower() in (".json", ".jsonl"))
    if not files:
        sys.exit(f"No .json/.jsonl files found in {target}")

    conninfo = (
        f"host={os.getenv('PGHOST', 'localhost')} port={os.getenv('PGPORT', '5432')} "
        f"dbname={os.environ['POSTGRES_DB']} user={os.environ['POSTGRES_USER']} "
        f"password={os.environ['POSTGRES_PASSWORD']}"
    )
    with psycopg.connect(conninfo) as conn:
        for p in files:
            print(f"Loading {p.name} ...")
            try:
                load_file(conn, p)
            except Exception as e:
                conn.rollback()                       # undo the half-finished insert
                with conn.cursor() as cur:            # ...but keep a record of the failure
                    cur.execute(
                        "INSERT INTO audit.load_log (source_file, status, message) "
                        "VALUES (%s, 'failed', %s)", (p.name, str(e)[:500]))
                conn.commit()
                print(f"  FAILED: {e}")


if __name__ == "__main__":
    main()