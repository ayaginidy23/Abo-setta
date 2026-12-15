"""
run_pipeline.py - runs the whole data pipeline with ONE command, in the right order.

    bronze (load JSON) -> explore views -> silver -> gold -> [AI product matching] -> AI enrichment
    -> AI catalog builder -> anomaly detection -> sales forecast -> data quality

Input : the JSON file(s) in ./data, the SQL files in ./scripts and ./sql, settings in .env
Output: all layers rebuilt in Postgres + one row per step in audit.pipeline_runs
        (step name, status, duration, error message if any)
Usage :
    python run_pipeline.py              -> full run (reloads the JSON too)
    python run_pipeline.py --skip-load  -> keep bronze as is, rebuild everything after it
    python run_pipeline.py --with-ai    -> also run the LLM parts: product matching, catalog names,
                                           anomaly explanations (needs Ollama running)
    python run_pipeline.py --verbose    -> also print the full output of every step
Needs : Docker Desktop running and the containers started (docker compose up -d).
        Uses only the Python standard library: nothing to pip install.
"""
import argparse
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

PROJECT_DIR = Path(__file__).resolve().parent

# Order matters: each step reads what the previous one built
SQL_STEPS = [
    ("explore_views",       "scripts/create_explore_views.sql"),
    ("explore_child_views", "scripts/create_explore_child_views.sql"),
    ("silver_functions",    "sql/silver_functions.sql"),
    ("silver_build",        "sql/silver_build.sql"),
    ("gold_build",          "sql/gold_build.sql"),
    ("ai_product_matching", None),                      # Python step, only with --with-ai
    ("gold_ai_enrichment",  "sql/gold_ai_enrichment.sql"),
    ("ai_catalog_builder",  None),                      # Python step (LLM names only with --with-ai)
    ("ai_anomalies",        None),                      # Python step (LLM explanations only with --with-ai)
    ("ai_forecast",         None),                      # Python step (statistics, no LLM)
    ("dq_checks",           "sql/dq_checks.sql"),
]

# Python steps: script + extra arguments when the LLM is OFF
PY_STEPS = {
    "ai_product_matching": ("ai/product_matching.py", []),
    "ai_catalog_builder":  ("ai/catalog_builder.py", ["--no-llm"]),
    "ai_anomalies":        ("ai/anomaly_detection.py", ["--no-llm"]),
    "ai_forecast":         ("ai/forecast.py", []),
}


def read_env() -> dict:
    """Read KEY=VALUE pairs from .env (same file docker compose uses)."""
    env = {}
    for line in (PROJECT_DIR / ".env").read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            key, value = line.split("=", 1)
            env[key.strip()] = value.strip()
    return env


def run(cmd: list) -> subprocess.CompletedProcess:
    """Run a command from the project folder and capture its output as UTF-8 text."""
    return subprocess.run(cmd, cwd=PROJECT_DIR, capture_output=True,
                          text=True, encoding="utf-8", errors="replace")


def psql(env: dict, *args) -> subprocess.CompletedProcess:
    """Run psql inside the Postgres container; stop at the first SQL error."""
    return run(["docker", "compose", "exec", "-T", "postgres", "psql",
                "-U", env["POSTGRES_USER"], "-d", env["POSTGRES_DB"],
                "-v", "ON_ERROR_STOP=1", "-P", "pager=off", *args])


def log_step(env: dict, run_id: str, step: str, status: str, seconds: float, message: str = ""):
    """Write one row into audit.pipeline_runs (message quotes are escaped for SQL)."""
    msg = message.replace("'", "''")[:500]
    psql(env, "-q", "-c",
         "INSERT INTO audit.pipeline_runs (run_id, step, status, seconds, message) "
         f"VALUES ('{run_id}', '{step}', '{status}', {seconds:.1f}, '{msg}');")


def main():
    # Windows terminals may not default to UTF-8: avoid crashes on Arabic text or check marks
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

    parser = argparse.ArgumentParser(description="Run the project5 data pipeline")
    parser.add_argument("--skip-load", action="store_true", help="do not reload the JSON into bronze")
    parser.add_argument("--with-ai", action="store_true", help="run the AI product matching step")
    parser.add_argument("--verbose", action="store_true", help="print the full output of every step")
    args = parser.parse_args()

    env = read_env()
    run_id = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    print(f"Pipeline run {run_id}\n")

    # 0) Postgres must be up, and the run log table must exist
    check = psql(env, "-q", "-c", """
        CREATE SCHEMA IF NOT EXISTS audit;
        CREATE TABLE IF NOT EXISTS audit.pipeline_runs (
            run_id     TEXT,
            step       TEXT,
            status     TEXT,          -- ok | failed
            seconds    NUMERIC,
            message    TEXT,
            logged_at  TIMESTAMPTZ DEFAULT now()
        );""")
    if check.returncode != 0:
        sys.exit("Cannot reach Postgres. Is Docker running? Try: docker compose up -d\n" + check.stderr)

    steps = [] if args.skip_load else [("bronze_load", None)]
    steps += [s for s in SQL_STEPS if s[0] != "ai_product_matching" or args.with_ai]

    # 1) Copy the SQL folders into the container (so psql can read the latest version)
    for folder in ("scripts", "sql"):
        copy = run(["docker", "compose", "cp", folder, "postgres:/tmp/"])
        if copy.returncode != 0:
            sys.exit(f"Could not copy {folder}/ into the container:\n{copy.stderr}")

    # 2) Run every step in order; stop at the first failure
    total_start = time.time()
    for step, sql_file in steps:
        start = time.time()
        if step == "bronze_load":
            result = run(["docker", "compose", "run", "--rm", "--build", "loader"])
        elif step in PY_STEPS:
            script, no_llm_args = PY_STEPS[step]
            result = run([sys.executable, script] + ([] if args.with_ai else no_llm_args))
        else:
            result = psql(env, "-f", f"/tmp/{sql_file}")
        seconds = time.time() - start

        output = (result.stdout or "") + (result.stderr or "")
        failed = result.returncode != 0 or "FAILED" in (result.stdout or "")

        if failed:
            error_line = next((l for l in output.splitlines() if "ERROR" in l or "FAILED" in l),
                              output.strip()[-300:])
            log_step(env, run_id, step, "failed", seconds, error_line)
            print(f"  ✗ {step:<22} failed after {seconds:.1f}s\n\n{output}")
            sys.exit(1)

        log_step(env, run_id, step, "ok", seconds)
        print(f"  ✓ {step:<22} {seconds:6.1f}s")
        if args.verbose:
            print(output)

    print(f"\nPipeline finished in {time.time() - total_start:.1f}s\n")

    # 3) Show the data quality results of this run
    dq = psql(env, "-c", """
        SELECT check_name, severity, failed_rows, total_rows, fail_pct || '%' AS fail_pct
        FROM audit.dq_results
        WHERE run_id = (SELECT max(run_id) FROM audit.dq_results)
        ORDER BY CASE severity WHEN 'critical' THEN 1 WHEN 'warning' THEN 2 ELSE 3 END,
                 fail_pct DESC;""")
    print("Data quality results:\n" + dq.stdout)


if __name__ == "__main__":
    main()