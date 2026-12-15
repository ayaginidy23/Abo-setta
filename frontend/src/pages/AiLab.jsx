// AiLab.jsx - the four extra AI tools: Catalog Builder, Anomalies, Forecast, Executive Report
import { useState } from "react";
import { FlaskConical, PackagePlus, Activity, TrendingUp, FileText, Check, X, Printer, Wand2 } from "lucide-react";
import { getJSON, postJSON, fmt } from "../api.js";
import { useT, useApp } from "../i18n.jsx";
import { Card, Kpi, Table, Badge, ForecastBox, useData, Loading } from "../components.jsx";

// ---------- A: catalog builder ----------
function CatalogTab() {
  const t = useT();
  const state = useData(() => getJSON("/api/catalog"));
  const [status, setStatus] = useState({});
  if (!state.data) return <Loading state={state} />;
  const rows = state.data;
  const review = async (r, s) => {
    await postJSON("/api/catalog/review", { group_id: r.group_id, status: s });
    setStatus((x) => ({ ...x, [r.group_id]: s }));
  };
  const total = rows.reduce((s, r) => s + Number(r.revenue || 0), 0);
  const accepted = rows.filter((r) => (status[r.group_id] || r.status) === "accepted").length;
  return (
    <>
      <p className="muted">{t("catalogSub")}</p>
      <div className="kpis">
        <Kpi icon={PackagePlus} label={t("suggestions")} value={fmt(rows.length)} />
        <Kpi icon={TrendingUp} label={`${t("revenueCovered")} (${t("egp")})`} value={fmt(total)} />
        <Kpi icon={Check} label={t("accepted")} value={fmt(accepted)} />
        <Kpi icon={Activity} label={t("pending")} value={fmt(rows.length - accepted)} />
      </div>
      <Card title={t("suggestions")}>
        <Table rows={rows} max={300} columns={[
          { key: "suggested_name", label: t("suggestedName"), render: (r) => <b>{r.suggested_name}</b> },
          { key: "category", label: t("category"), render: (r) => r.category ? <Badge>{r.category}</Badge> : "–" },
          { key: "members", label: t("spellings"), render: (r) => <span className="muted">{(r.members || []).slice(0, 4).join(" · ")}{r.member_count > 4 ? " …" : ""}</span> },
          { key: "sales_lines", label: t("invoices"), num: true },
          { key: "revenue", label: t("revenue"), num: true },
          { key: "typical_price", label: t("typicalPrice"), num: true, digits: 2 },
          { key: "named_by", label: t("namedBy"), render: (r) => <Badge tone={r.named_by === "llm" ? "good" : ""}>{r.named_by === "llm" ? "AI" : "–"}</Badge> },
          { key: "decision", label: t("decision"), render: (r) => {
              const s = status[r.group_id] || r.status;
              return (
                <div className="review">
                  <button className={s === "accepted" ? "ok on" : "ok"} onClick={() => review(r, "accepted")}><Check size={14} /></button>
                  <button className={s === "rejected" ? "no on" : "no"} onClick={() => review(r, "rejected")}><X size={14} /></button>
                </div>
              );
            } },
        ]} />
      </Card>
    </>
  );
}

// ---------- B: anomalies ----------
function AnomaliesTab() {
  const t = useT();
  const { lang } = useApp();
  const state = useData(() => getJSON("/api/anomalies"));
  if (!state.data) return <Loading state={state} />;
  const rows = state.data;
  if (!rows.length) return <Card><p className="muted">{t("noAnomalies")}</p></Card>;
  return (
    <>
      <p className="muted">{t("anomaliesSub")}</p>
      <div className="anomalies">
        {rows.map((a) => {
          const explanation = lang === "ar" ? a.explanation_ar : a.explanation_en;
          return (
            <Card key={a.anomaly_id} className={`anomaly ${a.severity}`}>
              <div className="anomaly-head">
                <Badge tone={a.severity === "high" ? "bad" : "warn"}>{t(a.severity)}</Badge>
                <b>{t(`kind_${a.kind}`)}</b>
                <span className="muted">{a.event_date}</span>
              </div>
              <p dir="auto">{lang === "ar" ? a.summary_ar : a.summary_en}</p>
              <div className="anomaly-numbers">
                <div><small className="muted">{t(`kind_${a.kind}`)}</small><b>{fmt(a.value, 2)}</b></div>
                <div><small className="muted">{t("normalValue")}</small><b>{fmt(a.expected, 2)}</b></div>
                <div><small className="muted">z</small><b>{fmt(a.score, 1)}</b></div>
              </div>
              {explanation && <div className="answer" dir="auto"><Wand2 size={14} className="gold" /> <b>{t("aiExplains")}:</b> {explanation}</div>}
            </Card>
          );
        })}
      </div>
    </>
  );
}

// ---------- D: forecast ----------
function ForecastTab() {
  const t = useT();
  const state = useData(() => getJSON("/api/forecast"));
  if (!state.data) return <Loading state={state} />;
  const { meta, series } = state.data;
  if (!meta) return <Card><p className="muted">{t("noForecast")}</p></Card>;
  const change = meta.last_period_total ? (100 * (meta.next_total - meta.last_period_total)) / meta.last_period_total : null;
  return (
    <>
      <p className="muted">{t("forecastSub", { d: meta.backtest_days })}</p>
      <div className="kpis">
        <Kpi icon={TrendingUp} label={`${t("next30", { d: meta.horizon_days })} (${t("egp")})`} value={fmt(meta.next_total)}
             delta={change} note={t("vsLast", { d: meta.horizon_days })} />
        <Kpi icon={Activity} label={t("accuracy")} value={`${fmt(meta.backtest_accuracy, 1)}%`} note={`1 − WAPE · ${meta.backtest_days}d`} />
        <Kpi icon={FlaskConical} label={t("model")} value={<span className="small-value">Holt (damped)</span>}
             note={`α ${meta.alpha} · β ${meta.beta}`} />
      </div>
      <Card title={t("tab_forecast")}>
        <ForecastBox data={series} labels={{ actual: t("actual"), forecast: t("forecastLine"), band: t("band") }} />
      </Card>
    </>
  );
}

// ---------- C: executive report ----------
function renderMarkdown(md) {
  // tiny markdown renderer: ## headings, - bullets, 1. numbered, **bold**
  const bold = (s) => s.split(/(\*\*[^*]+\*\*)/g).map((p, i) => p.startsWith("**") ? <b key={i}>{p.slice(2, -2)}</b> : p);
  const out = [];
  let list = null;
  const flush = () => { if (list) { out.push(list.ordered ? <ol key={out.length}>{list.items}</ol> : <ul key={out.length}>{list.items}</ul>); list = null; } };
  md.split("\n").forEach((line, i) => {
    const l = line.trim();
    const num = l.match(/^\d+[.)]\s+(.*)/);
    if (l.startsWith("#")) { flush(); out.push(<h2 key={i}>{bold(l.replace(/^#+\s*/, ""))}</h2>); }
    else if (/^[-*•]\s+/.test(l)) { if (!list || list.ordered) { flush(); list = { ordered: false, items: [] }; } list.items.push(<li key={i}>{bold(l.replace(/^[-*•]\s+/, ""))}</li>); }
    else if (num) { if (!list || !list.ordered) { flush(); list = { ordered: true, items: [] }; } list.items.push(<li key={i}>{bold(num[1])}</li>); }
    else if (l) { flush(); out.push(<p key={i}>{bold(l)}</p>); }
  });
  flush();
  return out;
}

function ReportTab() {
  const t = useT();
  const { lang } = useApp();
  const state = useData(() => getJSON(`/api/report?lang=${lang}`), [lang]);
  const [busy, setBusy] = useState(false);
  const [fresh, setFresh] = useState(null);
  const generate = async () => {
    setBusy(true);
    try { setFresh(await postJSON(`/api/report?lang=${lang}`, {})); } finally { setBusy(false); }
  };
  const report = fresh && fresh.lang === lang ? fresh : state.data;
  return (
    <>
      <p className="muted no-print">{t("reportSub")}</p>
      <div className="report-actions">
        <button className="gold-btn" disabled={busy} onClick={generate}><Wand2 size={16} /> {busy ? t("generating") : t("generate")}</button>
        {report && <button className="pill" onClick={() => window.print()}><Printer size={16} /> {t("print")}</button>}
      </div>
      {state.loading && !report ? <Loading state={state} /> : report ? (
        <Card className="report">
          <div className="muted report-meta">{t("generatedAt")}: {String(report.created_at).slice(0, 16)} · {report.seconds}s · qwen3.5 (local)</div>
          <div dir="auto">{renderMarkdown(report.content || "")}</div>
        </Card>
      ) : <Card><p className="muted">{t("noReport")}</p></Card>}
    </>
  );
}

const TABS = [
  { id: "catalog", icon: PackagePlus, component: CatalogTab },
  { id: "anomalies", icon: Activity, component: AnomaliesTab },
  { id: "forecast", icon: TrendingUp, component: ForecastTab },
  { id: "report", icon: FileText, component: ReportTab },
];

export default function AiLab() {
  const t = useT();
  const [tab, setTab] = useState("catalog");
  const Current = TABS.find((x) => x.id === tab).component;
  return (
    <>
      <div className="page-head no-print"><div>
        <h1><FlaskConical size={22} className="gold" /> {t("aiLabTitle")}</h1>
        <p className="muted">{t("aiLabSub")}</p>
      </div></div>
      <div className="subtabs no-print">
        {TABS.map(({ id, icon: Icon }) => (
          <button key={id} className={tab === id ? "on" : ""} onClick={() => setTab(id)}><Icon size={16} /> {t(`tab_${id}`)}</button>
        ))}
      </div>
      <Current />
    </>
  );
}