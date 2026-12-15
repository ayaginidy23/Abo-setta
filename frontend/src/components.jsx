// components.jsx - reusable UI pieces: cards, KPI tiles, tables, charts, notifications
import { useEffect, useState } from "react";
import {
  BarChart, Bar, AreaChart, Area, LineChart, Line, PieChart, Pie, Cell, XAxis, YAxis, Tooltip,
  CartesianGrid, ResponsiveContainer, Legend,
} from "recharts";
import { AlertOctagon, AlertTriangle, CheckCircle2, Info } from "lucide-react";
import { fmt } from "./api.js";
import { useT, useApp } from "./i18n.jsx";

// Chart colors: gold family + neutrals (same in light and dark)
export const COLORS = ["#C9A227", "#8C6D1F", "#E6C866", "#6B7280", "#B45309", "#D6B85A"];

export function Card({ title, children, right, className = "" }) {
  return (
    <section className={`card ${className}`}>
      {(title || right) && <div className="card-head"><h3>{title}</h3>{right}</div>}
      {children}
    </section>
  );
}

// KPI tile with icon, value and an optional change vs last month
export function Kpi({ icon: Icon, label, value, delta, note }) {
  return (
    <div className="kpi">
      <div className="kpi-icon">{Icon && <Icon size={20} />}</div>
      <div className="kpi-body">
        <div className="kpi-label">{label}</div>
        <div className="kpi-value">{value}</div>
        {delta !== undefined && delta !== null && (
          <div className={`kpi-delta ${delta >= 0 ? "up" : "down"}`}>{delta >= 0 ? "▲" : "▼"} {fmt(Math.abs(delta), 1)}% <span>{note}</span></div>
        )}
        {(delta === undefined || delta === null) && note && <div className="kpi-note">{note}</div>}
      </div>
    </div>
  );
}

// Older simple tile, still used by some pages
export function Stat({ label, value, note, tone }) {
  return (
    <div className={`stat ${tone || ""}`}>
      <div className="stat-label">{label}</div>
      <div className="stat-value">{value}</div>
      {note && <div className="stat-note">{note}</div>}
    </div>
  );
}

export function Badge({ children, tone }) {
  return <span className={`badge ${tone || ""}`}>{children}</span>;
}

const LEVEL_ICON = { critical: AlertOctagon, warning: AlertTriangle, success: CheckCircle2, info: Info };

// One notification: icon by level + translated text from its code
export function NotificationItem({ n }) {
  const t = useT();
  const { lang } = useApp();
  const Icon = LEVEL_ICON[n.level] || Info;
  const when = n.when ? String(n.when).slice(0, 16) : "";
  const text = lang === "ar" ? n.text_ar : n.text_en;               // AI-written texts come in both languages
  return (
    <div className={`notif ${n.level}`}>
      <Icon size={18} />
      <div>
        <div className="notif-text">{t(`n_${n.code}`, { v: fmt(n.value, 1), check: n.check, when, text, r: fmt(n.revenue), d: n.days })}</div>
        <div className="notif-level">{t(n.level)}</div>
      </div>
    </div>
  );
}

export function Banner({ children }) {
  return <div className="banner"><Info size={18} /><div>{children}</div></div>;
}

// Generic table: columns = [{key, label, num, render}]
export function Table({ columns, rows, max = 200 }) {
  if (!rows?.length) return <p className="muted">–</p>;
  return (
    <div className="table-wrap">
      <table>
        <thead>
          <tr>{columns.map((c) => <th key={c.key} className={c.num ? "num" : ""}>{c.label || c.key}</th>)}</tr>
        </thead>
        <tbody>
          {rows.slice(0, max).map((r, i) => (
            <tr key={i}>
              {columns.map((c) => (
                <td key={c.key} className={c.num ? "num" : ""} dir="auto">
                  {c.render ? c.render(r) : c.num ? fmt(r[c.key], c.digits ?? 0) : String(r[c.key] ?? "–")}
                </td>
              ))}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

export const autoColumns = (rows) =>
  rows?.length ? Object.keys(rows[0]).map((k) => ({ key: k, num: typeof rows[0][k] === "number", digits: 2 })) : [];

const axis = { tick: { fontSize: 12, fill: "var(--muted)" }, stroke: "var(--border)" };
const tooltip = { contentStyle: { background: "var(--card)", border: "1px solid var(--border)", borderRadius: 10, color: "var(--text)" } };

export function BarBox({ data, x, bars, height = 280 }) {
  return (
    <ResponsiveContainer width="100%" height={height}>
      <BarChart data={data} margin={{ left: 10, right: 10 }}>
        <CartesianGrid strokeDasharray="3 3" vertical={false} stroke="var(--border)" />
        <XAxis dataKey={x} {...axis} />
        <YAxis tickFormatter={(v) => fmt(v)} {...axis} />
        <Tooltip formatter={(v) => fmt(v, 2)} {...tooltip} cursor={{ fill: "var(--hover)" }} />
        {bars.length > 1 && <Legend />}
        {bars.map((b, i) => <Bar key={b.key} dataKey={b.key} name={b.label || b.key} fill={b.color || COLORS[i]} radius={[6, 6, 0, 0]} />)}
      </BarChart>
    </ResponsiveContainer>
  );
}

export function AreaBox({ data, x, areas, height = 300 }) {
  return (
    <ResponsiveContainer width="100%" height={height}>
      <AreaChart data={data} margin={{ left: 10, right: 10 }}>
        <defs>
          {areas.map((a, i) => (
            <linearGradient key={a.key} id={`g-${a.key}`} x1="0" y1="0" x2="0" y2="1">
              <stop offset="0%" stopColor={a.color || COLORS[i]} stopOpacity={0.45} />
              <stop offset="100%" stopColor={a.color || COLORS[i]} stopOpacity={0.02} />
            </linearGradient>
          ))}
        </defs>
        <CartesianGrid strokeDasharray="3 3" vertical={false} stroke="var(--border)" />
        <XAxis dataKey={x} {...axis} />
        <YAxis tickFormatter={(v) => fmt(v)} {...axis} />
        <Tooltip formatter={(v) => fmt(v, 2)} {...tooltip} />
        <Legend />
        {areas.map((a, i) => (
          <Area key={a.key} type="monotone" dataKey={a.key} name={a.label || a.key} stroke={a.color || COLORS[i]}
                strokeWidth={2.5} fill={`url(#g-${a.key})`} />
        ))}
      </AreaChart>
    </ResponsiveContainer>
  );
}

// Forecast chart: actual line + forecast line + shaded 95% range
export function ForecastBox({ data, labels, height = 320 }) {
  const rows = data.map((r) => ({ ...r, range: r.lower !== null && r.lower !== undefined ? [r.lower, r.upper] : null }));
  return (
    <ResponsiveContainer width="100%" height={height}>
      <AreaChart data={rows} margin={{ left: 10, right: 10 }}>
        <CartesianGrid strokeDasharray="3 3" vertical={false} stroke="var(--border)" />
        <XAxis dataKey="date" {...axis} minTickGap={30} />
        <YAxis tickFormatter={(v) => fmt(v)} {...axis} />
        <Tooltip formatter={(v) => (Array.isArray(v) ? `${fmt(v[0])} – ${fmt(v[1])}` : fmt(v))} {...tooltip} />
        <Legend />
        <Area dataKey="range" name={labels.band} stroke="none" fill="#C9A227" fillOpacity={0.18} />
        <Area dataKey="actual" name={labels.actual} stroke="#6B7280" fill="none" strokeWidth={1.8} dot={false} />
        <Area dataKey="forecast" name={labels.forecast} stroke="#C9A227" fill="none" strokeWidth={2.5} strokeDasharray="6 4" dot={false} />
      </AreaChart>
    </ResponsiveContainer>
  );
}

export function LineBox({ data, x, lines, height = 280 }) {
  return (
    <ResponsiveContainer width="100%" height={height}>
      <LineChart data={data} margin={{ left: 10, right: 10 }}>
        <CartesianGrid strokeDasharray="3 3" vertical={false} stroke="var(--border)" />
        <XAxis dataKey={x} {...axis} />
        <YAxis tickFormatter={(v) => fmt(v)} {...axis} />
        <Tooltip formatter={(v) => fmt(v, 2)} {...tooltip} />
        {lines.map((l, i) => <Line key={l.key} dataKey={l.key} name={l.label || l.key} stroke={l.color || COLORS[i]} strokeWidth={2.5} dot={data.length < 3} />)}
      </LineChart>
    </ResponsiveContainer>
  );
}

export function DonutBox({ data, nameKey, valueKey, height = 260 }) {
  return (
    <ResponsiveContainer width="100%" height={height}>
      <PieChart>
        <Pie data={data} dataKey={valueKey} nameKey={nameKey} innerRadius="58%" outerRadius="85%" paddingAngle={2} stroke="none">
          {data.map((_, i) => <Cell key={i} fill={COLORS[i % COLORS.length]} />)}
        </Pie>
        <Tooltip formatter={(v) => fmt(v, 1)} {...tooltip} />
        <Legend />
      </PieChart>
    </ResponsiveContainer>
  );
}

// Loads data and reloads when deps change
export function useData(loader, deps = []) {
  const [state, setState] = useState({ data: null, error: null, loading: true });
  const reload = () => {
    setState((s) => ({ ...s, loading: true }));
    loader().then((data) => setState({ data, error: null, loading: false }))
      .catch((error) => setState({ data: null, error: String(error), loading: false }));
  };
  useEffect(reload, deps); // eslint-disable-line react-hooks/exhaustive-deps
  return { ...state, reload };
}

export function Loading({ state }) {
  const t = useT();
  if (state.error) return <div className="error">{t("loadError")}<br /><small>{state.error}</small></div>;
  return <p className="muted">{t("loading")}</p>;
}