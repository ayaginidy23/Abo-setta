"""
forecast.py - sales forecast for the next 30 days, with an honest accuracy test.

Model (pure numpy, fast, explainable):
    1. Daily revenue series (days without sales = 0).
    2. Weekday effect: how much each weekday is above / below the average (e.g. Fridays are quiet).
    3. Holt's DAMPED trend (exponential smoothing with level + a trend that slowly fades, phi = 0.9)
       on the series without the weekday effect. Damping avoids "sales grow forever" forecasts.
       alpha / beta are chosen automatically by grid search (lowest one-step error).
    4. Forecast = trend forecast + weekday effect, never below 0.
       Band (95%) widens with the horizon.
Backtest: the model is trained WITHOUT the last 14 days and asked to predict them.
          Accuracy = 1 - WAPE (weighted absolute % error) -> a number you can defend in the presentation.

Input : gold.kpi_daily_sales
Output: ai.forecast_daily (history + next 30 days) and ai.forecast_meta (model, accuracy, totals)
Usage : python ai/forecast.py [--horizon 30]
"""
import argparse
from datetime import timedelta

import numpy as np

from common import connect, utf8_stdout

SETUP = """
DROP TABLE IF EXISTS ai.forecast_daily;
CREATE TABLE ai.forecast_daily (
    date      DATE PRIMARY KEY,
    actual    NUMERIC,       -- real revenue (history only)
    forecast  NUMERIC,       -- model value (future only)
    lower     NUMERIC,
    upper     NUMERIC
);
CREATE TABLE IF NOT EXISTS ai.forecast_meta (
    created_at        TIMESTAMPTZ DEFAULT now(),
    model             TEXT,
    alpha             NUMERIC,
    beta              NUMERIC,
    history_days      INT,
    horizon_days      INT,
    backtest_days     INT,
    backtest_accuracy NUMERIC,   -- 1 - WAPE, in %
    next_total        NUMERIC,   -- forecast revenue for the horizon
    last_period_total NUMERIC    -- real revenue of the same number of past days
);
"""


PHI = 0.9   # trend damping: the trend loses 10% of its strength every day ahead


def holt(y, alpha, beta, phi=PHI):
    """Holt's damped trend. Returns (level, trend, one-step-ahead errors)."""
    level, trend, errors = y[0], (y[1] - y[0]) if len(y) > 1 else 0.0, []
    for t in range(1, len(y)):
        pred = level + phi * trend
        errors.append(y[t] - pred)
        new_level = alpha * y[t] + (1 - alpha) * (level + phi * trend)
        trend = beta * (new_level - level) + (1 - beta) * phi * trend
        level = new_level
    return level, trend, np.array(errors)


def fit_and_forecast(dates, values, horizon):
    y = np.asarray(values, dtype=float)
    dow = np.array([d.weekday() for d in dates])
    mean = y.mean()
    effect = np.array([y[dow == k].mean() - mean if np.any(dow == k) else 0.0 for k in range(7)])
    adjusted = y - effect[dow]

    best = None
    for a in np.arange(0.05, 0.95, 0.05):                  # grid search for the smoothing factors
        for b in np.arange(0.0, 0.55, 0.05):
            level, trend, err = holt(adjusted, a, b)
            sse = float(np.sum(err[7:] ** 2)) if len(err) > 7 else float(np.sum(err ** 2))
            if best is None or sse < best[0]:
                best = (sse, a, b, level, trend, err)
    _, alpha, beta, level, trend, err = best
    sigma = float(np.std(err[7:])) if len(err) > 7 else float(np.std(err))

    future_dates = [dates[-1] + timedelta(days=h) for h in range(1, horizon + 1)]
    out = []
    for h, d in enumerate(future_dates, start=1):
        damped = sum(PHI ** i for i in range(1, h + 1))          # phi + phi^2 + ... + phi^h
        point = max(0.0, level + damped * trend + effect[d.weekday()])
        band = 1.96 * sigma * np.sqrt(1 + (h - 1) * alpha ** 2)
        out.append((d, point, max(0.0, point - band), point + band))
    return out, alpha, beta


def main():
    utf8_stdout()
    ap = argparse.ArgumentParser(description="30-day sales forecast with backtest")
    ap.add_argument("--horizon", type=int, default=30)
    ap.add_argument("--backtest", type=int, default=14)
    args = ap.parse_args()

    with connect() as conn:
        rows = conn.execute("""
            SELECT d.date, COALESCE(k.revenue, 0) AS revenue
            FROM gold.dim_date d LEFT JOIN gold.kpi_daily_sales k USING (date)
            WHERE d.date BETWEEN (SELECT min(date) FROM gold.kpi_daily_sales)
                             AND (SELECT max(date) FROM gold.kpi_daily_sales)
            ORDER BY d.date""").fetchall()
        if len(rows) < 28:
            print(f"Only {len(rows)} days of sales: at least 28 are needed for a forecast.")
            return
        dates = [r["date"] for r in rows]
        values = [float(r["revenue"]) for r in rows]

        # 1) backtest: hide the last N days, predict them, measure the error
        test_n = args.backtest
        predicted, _, _ = fit_and_forecast(dates[:-test_n], values[:-test_n], test_n)
        actual = np.array(values[-test_n:])
        wape = np.sum(np.abs(actual - np.array([p[1] for p in predicted]))) / max(np.sum(actual), 1e-9)
        accuracy = round(100 * max(0.0, 1 - wape), 1)

        # 2) final model on all history
        future, alpha, beta = fit_and_forecast(dates, values, args.horizon)

        conn.execute(SETUP)
        with conn.cursor() as cur:
            cur.executemany("INSERT INTO ai.forecast_daily (date, actual) VALUES (%s, %s)", list(zip(dates, values)))
            cur.executemany("INSERT INTO ai.forecast_daily (date, forecast, lower, upper) VALUES (%s, %s, %s, %s)",
                            [(d, round(p, 2), round(lo, 2), round(hi, 2)) for d, p, lo, hi in future])
            next_total = sum(p for _, p, _, _ in future)
            last_total = sum(values[-args.horizon:])
            cur.execute("""INSERT INTO ai.forecast_meta (model, alpha, beta, history_days, horizon_days, backtest_days,
                                                         backtest_accuracy, next_total, last_period_total)
                           VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)""",
                        ("Holt damped trend + weekday effect", round(float(alpha), 2), round(float(beta), 2),
                         len(dates), args.horizon, test_n, accuracy, round(next_total, 2), round(last_total, 2)))
        conn.commit()
        print(f"History: {len(dates)} days | alpha={alpha:.2f} beta={beta:.2f}")
        print(f"Backtest on the last {test_n} days: accuracy {accuracy}%")
        print(f"Next {args.horizon} days forecast: {next_total:,.0f} EGP (last {args.horizon} days: {last_total:,.0f})")


if __name__ == "__main__":
    main()