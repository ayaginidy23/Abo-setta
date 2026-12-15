// Overview.jsx - info banner, KPI tiles, trend chart, notifications panel, AI impact, payments, segments
import { Wallet, Receipt, Calculator, Link2, Lightbulb } from "lucide-react";
import { getJSON, fmt } from "../api.js";
import { useT, useApp } from "../i18n.jsx";
import { Card, Kpi, Banner, AreaBox, DonutBox, BarBox, NotificationItem, useData, Loading } from "../components.jsx";

const load = async () => {
  const [overview, payments, quality] = await Promise.all([
    getJSON("/api/overview"), getJSON("/api/kpi/payments"), getJSON("/api/quality")]);
  return { ...overview, payments, checks: quality.latest.length };
};

const change = (cur, prev) => (prev ? (100 * (cur - prev)) / prev : null);

export default function Overview() {
  const t = useT();
  const { notifications, setPage } = useApp();
  const state = useData(load);
  if (!state.data) return <Loading state={state} />;
  const { totals, process, matching, monthly, segments, payments, checks } = state.data;

  const linked = matching.filter((m) => m.product_source !== "unmatched")
                         .reduce((s, m) => s + Number(m.pct_of_revenue || 0), 0);
  const last = monthly[monthly.length - 1] || {}, prev = monthly[monthly.length - 2] || {};
  const avg = totals.invoices ? totals.revenue / totals.invoices : 0;
  const lastAvg = last.invoices ? last.revenue / last.invoices : 0, prevAvg = prev.invoices ? prev.revenue / prev.invoices : 0;
  const pipeline = notifications.find((n) => n.code === "pipeline_run");
  const trend = monthly.map((m) => ({ ...m, [t("revenue")]: m.revenue, [t("expenses")]: m.expenses }));
  const sources = matching.map((m) => ({ name: t(m.product_source), value: Number(m.pct_of_revenue) }));

  return (
    <>
      <div className="page-head">
        <div>
          <h1>{t("overviewTitle")}</h1>
          <p className="muted">{t("period")}: {totals.first_date} → {totals.last_date} · {t("cancelledExcluded")}</p>
        </div>
      </div>

      <Banner>{t("infoBanner", { when: pipeline ? String(pipeline.when).slice(0, 16) : "–", checks, pct: fmt(linked, 1) })}</Banner>

      <div className="kpis">
        <Kpi icon={Wallet} label={`${t("revenue")} (${t("egp")})`} value={fmt(totals.revenue)}
             delta={change(last.revenue, prev.revenue)} note={t("vsLastMonth")} />
        <Kpi icon={Receipt} label={t("invoices")} value={fmt(totals.invoices)}
             delta={change(last.invoices, prev.invoices)} note={t("vsLastMonth")} />
        <Kpi icon={Calculator} label={`${t("avgInvoice")} (${t("egp")})`} value={fmt(avg)}
             delta={change(lastAvg, prevAvg)} note={t("vsLastMonth")} />
        <Kpi icon={Link2} label={t("aiCoverage")} value={`${fmt(linked, 1)}%`} note={t("beforeAi")} />
      </div>

      <div className="grid-main">
        <Card title={t("monthlyTrend")}>
          <AreaBox data={trend} x="year_month" areas={[{ key: t("revenue") }, { key: t("expenses"), color: "#6B7280" }]} />
        </Card>
        <Card title={t("alerts")} className="alerts-card">
          <div className="notif-list">
            {notifications.map((n, i) => <NotificationItem key={i} n={n} />)}
          </div>
        </Card>
      </div>

      <div className="grid-3">
        <Card title={t("aiImpact")}>
          <DonutBox data={sources} nameKey="name" valueKey="value" />
        </Card>
        <Card title={t("paymentMethods")}>
          <BarBox data={payments} x="method" bars={[{ key: "amount", label: t("revenue") }]} height={260} />
        </Card>
        <Card title={t("segments")}>
          <div className="segments">
            {segments.map((s) => (
              <div key={s.rfm_segment} className="segment">
                <span>{t(`seg_${s.rfm_segment}`)}</span>
                <b>{fmt(s.customers)} {t("customers")}</b>
                <small>{fmt(s.revenue)} {t("egp")}</small>
              </div>
            ))}
          </div>
        </Card>
      </div>

      <Card title={t("insightsTitle")} right={<Lightbulb size={18} className="gold" />}>
        <ul className="insights">
          <li>{t("insight1", { pct: fmt(process.pct_lines_manual_product, 1) })}</li>
          <li>{t("insight2", { n: fmt(process.stock_movements_from_sales) })}</li>
          <li>{t("insight3", { n: fmt(process.pending_approvals) })}</li>
        </ul>
      </Card>
    </>
  );
}