# Small Python base image (~50 MB instead of ~1 GB for the full one)
FROM python:3.12-slim

WORKDIR /app

# psycopg = Postgres driver | ijson = streaming JSON reader (low RAM for big files)
# Versions are pinned so the build gives the same result next month
RUN pip install --no-cache-dir "psycopg[binary]==3.2.*" "ijson==3.3.*"

COPY load_json.py .