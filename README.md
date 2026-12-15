# Company Name · Retail Data & AI Platform

> An end-to-end **data engineering + local AI** platform built during my internship.
> It turns a raw POS/ERP JSON export into a clean **medallion data warehouse** on PostgreSQL,
> measures data quality on every run, and adds **six AI tools that run 100% locally** (Ollama),
> all served through a bilingual (Arabic / English) React dashboard.

![Architecture](docs/architecture.png)

> **Privacy:** company data is **not** in this repository. Everything runs on one machine;
> no data is sent to any cloud service or external AI API.

---

## Table of contents
1. [The problem](#the-problem)
2. [What the platform does](#what-the-platform-does)
3. [Architecture](#architecture)
4. [Data pipeline (medallion)](#data-pipeline-medallion)
5. [AI features](#ai-features)
6. [Data quality & observability](#data-quality--observability)
7. [Dashboard](#dashboard)
8. [Tech stack](#tech-stack)
9. [Project structure](#project-structure)
10. [Getting started](#getting-started)
11. [Configuration](#configuration)
12. [Results](#results)
13. [Roadmap](#roadmap)

---

## The problem

The source system exports one JSON file that contains **25 stores** (tables): invoices, products,
customers, suppliers, purchases, ledger, inventory, expenses, approvals, audit logs and more.
Auditing the data revealed business problems that the system itself could not show:

| Finding | Impact |
|---|---|
| Sales lines are typed **by hand** instead of being chosen from the product catalog | Profit cannot be calculated; sold items are never deducted from stock |
| Sales lines have **no cost price** | No margin or profit reporting |
| **No stock movement** is created by sales | Stock in the system is overstated |
| Approval requests are **never answered** | The approval workflow is not used |
| Several columns are always empty or always the same value | Noise for analysis, removed in silver |

## What the platform does

- **Ingests** the JSON export into PostgreSQL (streaming, idempotent, logged).
- **Cleans and models** the data in four layers: bronze → explore → silver → gold (star schema).
- **Measures data quality** with 18 checks on every run and keeps rejected rows in quarantine.
- **Repairs the business gap with AI**: links hand-typed sales to catalog products, proposes the
  missing catalog products, explains unusual numbers, forecasts sales, answers questions in
  Arabic or English, and writes an executive report.
- **Serves everything** through a FastAPI backend and a React dashboard (Arabic / English, light / dark).
- **Runs with one command** (`run_pipeline.py`), every step timed and logged.

## Architecture

The diagram above (`docs/architecture.png`) shows the full flow. In short:

```mermaid
flowchart LR
    A[POS / ERP JSON export] --> B[Loader · Docker]
    B --> C[(Bronze<br/>raw JSONB)]
    C --> D[(Explore<br/>flattened views)]
    D --> E[(Silver<br/>clean, typed)]
    E --> F[(Gold<br/>star schema + KPIs)]
    F --> G[AI layer · Ollama<br/>qwen3.5 + bge-m3]
    G --> F
    F --> H[FastAPI]
    G --> H
    H --> I[React dashboard]
    E -. quality checks .-> Q[(Audit<br/>DQ results, logs)]
```

## Data pipeline (medallion)

| Layer | What happens | Main files |
|---|---|---|
| **Bronze** | Raw records stored as JSONB with row id, source file and load time (lineage). Re-loading a file replaces its rows (idempotent). | `loader/load_json.py` |
| **Explore** | JSON keys become columns; nested lists (invoice lines, payments) become child views. Column profiling decides what to keep. | `scripts/create_explore_views.sql`, `scripts/create_explore_child_views.sql`, `scripts/column_stats.sql` |
| **Silver** | Typed, deduplicated tables for all 25 stores. Cairo-time timestamps, Arabic name normalization (أ/إ/آ → ا, ة → ه, ى → ي), unified payment methods, quarantine of bad rows, no passwords or personal data. | `sql/silver_functions.sql`, `sql/silver_build.sql` |
| **Gold** | Star schema with surrogate keys: **6 dimensions** (date, branch, customer, product, sales rep, supplier) and **8 facts** (sales lines, payments, purchases, supplier ledger, stock movements, stock snapshot, expenses, approvals) + KPI views (monthly summary, RFM, ABC, sales reps vs target, stock health, payment methods). | `sql/gold_build.sql` |
| **AI enrichment** | Joins the AI product matches back to sales: catalog product, estimated cost and profit per line. | `sql/gold_ai_enrichment.sql` |

## AI features

All models run locally with **Ollama** on an 8 GB laptop: `qwen3.5:4b` (LLM) and `bge-m3`
(multilingual embeddings, Arabic + English). LLM answers follow strict **JSON schemas** and are
**cached**, so a re-run never repeats the same call.

| Tool | How it works | Human control |
|---|---|---|
| **Product Matching** | exact match after Arabic normalization → bge-m3 semantic similarity → LLM judge that picks from the top-3 catalog candidates. Resumable, time-budgeted. | approve / reject each match; dashboards update instantly |
| **Catalog Builder** | clusters the still-unmatched names with bge-m3; the LLM proposes one clean product name + category per cluster, with typical price and revenue covered. | accept / reject each suggestion |
| **Anomaly Detection** | robust z-score (median / MAD) on daily sales, prices per product and expenses; the LLM explains the top anomalies in Arabic and English. | shown as alerts |
| **Sales Forecast** | Holt damped trend + weekday effect (NumPy), 30-day forecast with a 95 % band, **honest backtest** on the last 14 days the model never saw. | — |
| **Text-to-SQL Agent** | schema RAG (bge-m3 picks the relevant tables) → LLM writes SQL → **sqlglot guardrails** (SELECT only, gold schema only, LIMIT) → read-only execution → **self-correction** on errors → answer in the user's language. Streams every step to the UI. | 👍 answers are stored as examples (agent memory) |
| **Executive Report** | SQL collects verified numbers; the LLM writes a management report using only those numbers (Arabic or English), printable to PDF. | — |

## Data quality & observability

- **18 checks per run**, grouped by severity (critical / warning / info): totals vs lines, invoices
  without lines, orphan customers / products / suppliers, stock balance vs last movement, negative
  stock, missing costs, duplicate Arabic names, manual products, pending approvals…
- Results are kept **per run** in `audit.dq_results` (quality can be followed over time).
- Rejected rows go to `audit.quarantine` **with the reason** — nothing is silently deleted.
- `audit.pipeline_runs` logs every pipeline step (status, seconds, error).
- `ai.agent_runs` logs every AI question (tables used, SQL, attempts, time, feedback).

## Dashboard

| Page | Content |
|---|---|
| **Overview** | KPI cards with month-over-month change, revenue vs expenses, live alerts, AI impact, payment methods, RFM segments |
| **AI Assistant** | ask questions in Arabic or English; see tables, SQL, retries, chart and answer live |
| **Product Matching** | AI decisions with similarity, method and reason; approve / reject |
| **AI Lab** | Catalog Builder · Anomalies · Forecast · Executive Report |
| **Customers & Products** | RFM table, ABC analysis, sales reps vs target, overstated stock |
| **Data Quality** | quality checks, pipeline log, AI agent history, quarantine |

Notifications, Arabic / English switch (full RTL) and light / dark theme are available on every page.

## Tech stack

| Area | Tools |
|---|---|
| Storage & modeling | PostgreSQL 16 (Docker, pgvector image), SQL (medallion, star schema) |
| Ingestion & orchestration | Python, ijson, psycopg 3, `run_pipeline.py` |
| AI | Ollama, qwen3.5:4b, bge-m3, NumPy, sqlglot |
| Backend | FastAPI, Server-Sent Events |
| Frontend | React 18, Vite, Recharts, lucide-react |
| Infrastructure | Docker Compose |

## Project structure

```
.
├── docker-compose.yml          # Postgres (+ pgAdmin, loader)
├── .env.example                # settings template (copy to .env)
├── run_pipeline.py             # one command for the whole pipeline
├── db/init.sql                 # base schemas
├── loader/                     # bronze: JSON -> Postgres (Docker image)
├── scripts/                    # explore views, profiling, column stats
├── sql/                        # silver, gold, AI enrichment, data quality
├── ai/                         # product matching, catalog builder, anomalies, forecast
├── backend/                    # FastAPI, Text-to-SQL agent, executive report
├── frontend/                   # React dashboard
└── docs/                       # architecture diagram
```

## Getting started

### Prerequisites
- Docker Desktop
- Python 3.11+
- Node.js 20 LTS
- [Ollama](https://ollama.com) with the two models:
  ```bash
  ollama pull qwen3.5:4b
  ollama pull bge-m3
  ```

### 1. Configure
```bash
cp .env.example .env          # then set a password
mkdir data                    # put the JSON export here (it is ignored by git)
```

### 2. Start the database
```bash
docker compose up -d
```

### 3. Python environment
```bash
python -m venv venv
venv\Scripts\activate          # Windows  (Linux / macOS: source venv/bin/activate)
pip install -r backend/requirements.txt
```

### 4. Run the pipeline
```bash
python run_pipeline.py --with-ai      # first run: load + all layers + AI (slow on a laptop)
python run_pipeline.py --skip-load    # later runs: rebuild layers, reuse cached AI answers (seconds)
```

### 5. Backend
```bash
cd backend
uvicorn main:app --reload --port 8000     # API docs: http://localhost:8000/docs
```

### 6. Frontend
```bash
cd frontend
npm install
npm run dev                                # http://localhost:5173
```

## Configuration

`.env` (never committed — see `.env.example`):

| Variable | Meaning |
|---|---|
| `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB` | database credentials |
| `PGPORT` | Postgres port (default 5432) |
| `LLM_MODEL` | Ollama LLM name, e.g. `qwen3.5:4b` |
| `EMBED_MODEL` | Ollama embedding model, e.g. `bge-m3` |
| `OLLAMA_URL` | Ollama address seen from containers |

Company name and logo: `frontend/src/brand.js` and `frontend/public/logo.png`.

## Results

> Fill in with the numbers you are allowed to share.

| Metric | Before | After |
|---|---|---|
| Sales revenue linked to a catalog product | 0 % | X % (AI matching) |
| Missing catalog products identified | — | X suggestions |
| Data quality checks per run | 0 | 18 |
| Time to rebuild every layer | manual | ~20 s, one command |

## Roadmap
- Scheduled runs (cron / Windows Task Scheduler) and incremental loads
- Write accepted catalog suggestions back to the source system
- Docker images for backend and frontend
- More evaluation of the Text-to-SQL agent on a fixed question set

---

**Author:** Your Name — Data Engineering & AI internship project
