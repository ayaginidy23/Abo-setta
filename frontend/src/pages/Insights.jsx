// Insights.jsx - customers (RFM), products (ABC), payment methods, sales reps and stock health
import { Users } from "lucide-react";
import { getJSON } from "../api.js";
import { useT } from "../i18n.jsx";
import { Card, Table, BarBox, Badge, useData, Loading } from "../components.jsx";

const load = async () => {
  const [customers, products, reps, inventory, payments] = await Promise.all(
    ["customers", "products", "reps", "inventory", "payments"].map((k) => getJSON(`/api/kpi/${k}`)));
  return { customers, products, reps, inventory, payments };
};
const SEG_TONE = { Champions: "good", Loyal: "good", "New / Promising": "", "Needs Attention": "warn",
                   "At Risk": "bad", "Lost / Hibernating": "bad" };

export default function Insights() {
  const t = useT();
  const state = useData(load);
  if (!state.data) return <Loading state={state} />;
  const { customers, products, reps, inventory, payments } = state.data;

  return (
    <>
      <div className="page-head"><div>
        <h1><Users size={22} className="gold" /> {t("insightsPageTitle")}</h1>
        <p className="muted">{t("insightsPageSub")}</p>
      </div></div>

      <div className="grid-2">
        <Card title={t("topProducts")}>
          <BarBox data={products.slice(0, 10)} x="product_name" bars={[{ key: "revenue", label: t("revenue") }]} />
        </Card>
        <Card title={t("paymentMethods")}>
          <BarBox data={payments} x="method" bars={[{ key: "amount", label: t("revenue") }]} />
        </Card>
      </div>

      <Card title={t("rfmTitle")}>
        <Table rows={customers} columns={[
          { key: "customer_name", label: t("customer") },
          { key: "rfm_segment", label: t("segment"), render: (r) => <Badge tone={SEG_TONE[r.rfm_segment]}>{t(`seg_${r.rfm_segment}`)}</Badge> },
          { key: "recency_days", label: t("daysSince"), num: true },
          { key: "frequency", label: t("invoices"), num: true },
          { key: "monetary", label: `${t("spent")} (${t("egp")})`, num: true },
          { key: "rfm_code", label: "R F M" },
        ]} />
      </Card>

      <Card title={t("abcTitle")}>
        <Table rows={products} max={100} columns={[
          { key: "product_name", label: t("product") },
          { key: "abc_class", label: t("class"), render: (r) => <Badge tone={r.abc_class === "A" ? "good" : r.abc_class === "B" ? "warn" : ""}>{r.abc_class}</Badge> },
          { key: "qty_sold", label: t("qty"), num: true },
          { key: "revenue", label: t("revenue"), num: true },
          { key: "invoices", label: t("invoices"), num: true },
          { key: "cumulative_revenue_pct", label: t("cumulative"), num: true, digits: 1 },
        ]} />
      </Card>

      <div className="grid-2">
        <Card title={t("repsTitle")}>
          <Table rows={reps} columns={[
            { key: "sales_rep_name", label: t("rep") }, { key: "year_month", label: t("month") },
            { key: "revenue", label: t("revenue"), num: true }, { key: "target", label: t("target"), num: true },
            { key: "achievement_pct", label: t("achieved"), num: true, digits: 1 },
          ]} />
        </Card>
        <Card title={t("stockTitle")}>
          <Table rows={inventory.filter((r) => Number(r.overstated_by) !== 0)} max={50} columns={[
            { key: "product_name", label: t("product") },
            { key: "qty_in_system", label: t("inSystem"), num: true },
            { key: "qty_expected", label: t("expected"), num: true },
            { key: "overstated_by", label: t("overstatedBy"), num: true },
          ]} />
        </Card>
      </div>
    </>
  );
}