// Matching.jsx - human-in-the-loop review of the AI product matches
import { useState } from "react";
import { ArrowLeftRight, Check, X } from "lucide-react";
import { getJSON, postJSON, fmt } from "../api.js";
import { useT } from "../i18n.jsx";
import { Card, Stat, Table, Badge, useData, Loading } from "../components.jsx";

const DECISIONS = ["all", "matched", "needs_review", "rejected", "no_match"];
const TONE = { matched: "good", needs_review: "warn", rejected: "bad", no_match: "" };

export default function Matching() {
  const t = useT();
  const [filter, setFilter] = useState("all");
  const state = useData(() => getJSON(`/api/matches${filter === "all" ? "" : `?decision=${filter}`}`), [filter]);
  const [reviews, setReviews] = useState({});

  const review = async (row, status) => {
    await postJSON("/api/matches/review", { manual_name_norm: row.manual_name_norm, review_status: status });
    setReviews((r) => ({ ...r, [row.manual_name_norm]: status }));
  };

  if (!state.data) return <Loading state={state} />;
  const { summary, rows } = state.data;
  const total = summary.reduce((s, x) => s + Number(x.revenue || 0), 0);

  return (
    <>
      <div className="page-head"><div>
        <h1><ArrowLeftRight size={22} className="gold" /> {t("matchingTitle")}</h1>
        <p className="muted">{t("matchingSub")}</p>
      </div></div>
      <div className="stats">
        {summary.map((s) => (
          <Stat key={s.decision} label={t(s.decision)} value={fmt(s.names)}
                note={`${fmt((100 * s.revenue) / total, 1)}% ${t("ofHandTyped")}`} tone={TONE[s.decision]} />
        ))}
      </div>
      <div className="chips">
        {DECISIONS.map((d) => <button key={d} className={filter === d ? "on" : ""} onClick={() => setFilter(d)}>{t(d)}</button>)}
      </div>
      <Card title={`${t("namesSorted")} · ${rows.length}`}>
        <Table rows={rows} max={300} columns={[
          { key: "manual_name", label: t("typedByCashier") },
          { key: "catalog_product_name", label: t("catalogProduct") },
          { key: "similarity", label: t("similarity"), num: true, digits: 2 },
          { key: "method", label: t("method") },
          { key: "decision", label: t("aiDecision"), render: (r) => <Badge tone={TONE[r.decision]}>{t(r.decision)}</Badge> },
          { key: "llm_reason", label: t("llmReason") },
          { key: "revenue", label: t("revenue"), num: true },
          { key: "review", label: t("humanReview"), render: (r) => {
              const status = reviews[r.manual_name_norm] || r.review_status;
              if (!r.catalog_product_id) return <span className="muted">{t("noCandidate")}</span>;
              return (
                <div className="review">
                  <button className={status === "approved" ? "ok on" : "ok"} onClick={() => review(r, "approved")}><Check size={14} /></button>
                  <button className={status === "rejected" ? "no on" : "no"} onClick={() => review(r, "rejected")}><X size={14} /></button>
                </div>
              );
            } },
        ]} />
      </Card>
    </>
  );
}